import AppKit
import SwiftUI
import WebKit
import UserNotifications
import TabMapCore

// Goes in Sources/Tabmap. Per-site permissions (camera, microphone, location, notifications)
// and per-site page zoom, remembered by host. One store, one prompt queue, one notification bridge.

// MARK: - Store

/// What Tabmap remembers about one site.
struct SiteRecord: Codable, Equatable {
    var permissions: [String: SitePermissionDecision] = [:]   // keyed by SitePermission.rawValue
    var zoom: Double?

    var isEmpty: Bool { permissions.isEmpty && zoom == nil }
}

@MainActor
final class SiteSettingsStore: ObservableObject {
    static let shared = SiteSettingsStore()

    private static let defaultsKey = "siteSettings.v1"
    private static let defaultZoomKey = "defaultPageZoom"

    /// Sites with anything remembered, by site key (see SiteRules.siteKey).
    @Published private(set) var sites: [String: SiteRecord] = [:]

    /// The zoom a site gets when it has none of its own.
    @Published var defaultZoom: Double {
        didSet {
            UserDefaults.standard.set(defaultZoom, forKey: Self.defaultZoomKey)
            NotificationCenter.default.post(name: .siteZoomChanged, object: nil)
        }
    }

    private init() {
        let stored = UserDefaults.standard.double(forKey: Self.defaultZoomKey)
        defaultZoom = stored > 0 ? SiteRules.clampZoom(stored) : 1.0
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([String: SiteRecord].self, from: data) {
            sites = decoded
        }
    }

    private func save() {
        sites = sites.filter { !$0.value.isEmpty }
        if let data = try? JSONEncoder().encode(sites) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    // Permissions

    func decision(_ kind: SitePermission, for site: String?) -> SitePermissionDecision {
        guard let site else { return .ask }
        return sites[site]?.permissions[kind.rawValue] ?? .ask
    }

    func setDecision(_ decision: SitePermissionDecision, _ kind: SitePermission, for site: String) {
        var record = sites[site] ?? SiteRecord()
        record.permissions[kind.rawValue] = decision == .ask ? nil : decision
        sites[site] = record
        save()
    }

    // Zoom

    /// The zoom this site shows at: its own, or the default.
    func zoom(for site: String?) -> Double {
        guard let site, let zoom = sites[site]?.zoom else { return defaultZoom }
        return zoom
    }

    func hasOwnZoom(_ site: String?) -> Bool {
        guard let site else { return false }
        return sites[site]?.zoom != nil
    }

    func setZoom(_ zoom: Double?, for site: String) {
        var record = sites[site] ?? SiteRecord()
        // Matching the default is the same as having none, so a later default change applies.
        if let zoom, abs(zoom - defaultZoom) > 0.001 {
            record.zoom = SiteRules.clampZoom(zoom)
        } else {
            record.zoom = nil
        }
        sites[site] = record
        save()
        NotificationCenter.default.post(name: .siteZoomChanged, object: site)
    }

    func forget(_ site: String) {
        sites[site] = nil
        save()
        NotificationCenter.default.post(name: .siteZoomChanged, object: site)
    }

    func forgetAll() {
        sites = [:]
        save()
        NotificationCenter.default.post(name: .siteZoomChanged, object: nil)
    }
}

extension Notification.Name {
    /// object: the site key whose zoom changed, or nil for every site.
    static let siteZoomChanged = Notification.Name("Tabmap.siteZoomChanged")
    /// View → Site Settings…: the island's site button opens its panel.
    static let showSitePanel = Notification.Name("Tabmap.showSitePanel")
}

// MARK: - Zoom

/// ⌘+, ⌘- and ⌘0 act on a web view and remember the result for its site.
@MainActor
enum SiteZoom {
    /// Called when a page commits a navigation and when a zoom setting changes:
    /// puts the web view at its site's zoom.
    static func apply(to webView: WKWebView) {
        let target = SiteSettingsStore.shared.zoom(for: SiteRules.siteKey(for: webView.url))
        if abs(webView.pageZoom - target) > 0.001 { webView.pageZoom = target }
    }

    static func zoomIn(_ webView: WKWebView?) { step(webView, direction: 1) }
    static func zoomOut(_ webView: WKWebView?) { step(webView, direction: -1) }

    static func reset(_ webView: WKWebView?) {
        guard let webView else { return }
        if let site = SiteRules.siteKey(for: webView.url) {
            SiteSettingsStore.shared.setZoom(nil, for: site)
        }
        webView.pageZoom = SiteSettingsStore.shared.defaultZoom
    }

    private static func step(_ webView: WKWebView?, direction: Int) {
        guard let webView else { return }
        let next = SiteRules.nextZoom(from: webView.pageZoom, direction: direction)
        webView.pageZoom = next
        if let site = SiteRules.siteKey(for: webView.url) {
            SiteSettingsStore.shared.setZoom(next, for: site)
        }
    }

    private static var keyMonitor: Any?

    /// ⌘+ is ⇧⌘= on most keyboards, which the ⌘= menu item does not catch: zoom in on either.
    /// Leaves the keys to the reader while it is showing (its text size uses the same ones).
    static func installKeys() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let combo = KeyCombo(event: event)
            let window = event.window
            let handled = MainActor.assumeIsolated { () -> Bool in
                let store = BrowserStore.shared
                guard !ReaderController.shared.isShown, !store.overviewShown,
                      let combo, combo.flags.contains(.shift),
                      KeyCombo(combo.key, combo.flags.subtracting(.shift)) == Shortcuts.shared.combo(.zoomIn),
                      let webView = store.frontWebView, window === webView.window
                else { return false }
                zoomIn(webView)
                return true
            }
            return handled ? nil : event
        }
    }

    /// Keeps one web view at its site's zoom when the setting changes elsewhere (another tab of
    /// the same site, the site panel, Settings). Hold on to the returned token for the web view's life.
    static func follow(_ webView: WKWebView) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: .siteZoomChanged, object: nil, queue: .main) { [weak webView] note in
            MainActor.assumeIsolated {
                guard let webView else { return }
                let site = note.object as? String
                if site == nil || site == SiteRules.siteKey(for: webView.url) { SiteZoom.apply(to: webView) }
            }
        }
    }
}

// MARK: - Permission prompts

/// One question waiting for the person.
@MainActor
final class PermissionRequest: Identifiable {
    let id = UUID()
    let site: String
    let kinds: [SitePermission]
    weak var webView: WKWebView?
    fileprivate var finish: ((Bool) -> Void)?

    fileprivate init(site: String, kinds: [SitePermission], webView: WKWebView, finish: @escaping (Bool) -> Void) {
        self.site = site
        self.kinds = kinds
        self.webView = webView
        self.finish = finish
    }

    var question: String {
        let names = kinds.map { $0.title.lowercased() }
        switch kinds {
        case [.notifications]: return "Allow \(site) to send notifications?"
        case [.location]: return "Allow \(site) to use your location?"
        default: return "Allow \(site) to use your \(names.joined(separator: " and "))?"
        }
    }

    var symbol: String {
        if kinds.contains(.camera) { return "video.fill" }
        return kinds.first.map { "\($0.symbol).fill" } ?? "questionmark"
    }
}

/// Decides permission requests: remembered answers straight away, everything else by asking
/// the person in a small card over the page that asked. Requests from pages in the background
/// wait until their page is in front.
@MainActor
final class PermissionCenter: ObservableObject {
    static let shared = PermissionCenter()

    @Published private(set) var pending: [PermissionRequest] = []

    private var store: SiteSettingsStore { .shared }

    /// The single entry point. `site` should be the asking frame's origin host.
    func decide(_ kinds: [SitePermission], site rawHost: String?, webView: WKWebView) async -> Bool {
        guard let site = SiteRules.siteKey(host: rawHost) else { return false }
        switch SiteRules.combined(kinds.map { store.decision($0, for: site) }) {
        case .allow: return true
        case .block: return false
        case .ask: break
        }
        // The same question from the same page (sites call getUserMedia twice) shares one card.
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            if let same = pending.first(where: { $0.webView === webView && $0.site == site && $0.kinds == kinds }) {
                let earlier = same.finish
                same.finish = { allowed in earlier?(allowed); continuation.resume(returning: allowed) }
                return
            }
            let request = PermissionRequest(site: site, kinds: kinds, webView: webView) { allowed in
                continuation.resume(returning: allowed)
            }
            pending.append(request)
        }
    }

    /// The person answered. `remember` stores it for the site (the default).
    func answer(_ request: PermissionRequest, allow: Bool, remember: Bool = true) {
        if remember {
            for kind in request.kinds { store.setDecision(allow ? .allow : .block, kind, for: request.site) }
        }
        resolve(request, allow)
        // Anything else waiting on the same site and kinds gets the same answer.
        if remember {
            for other in pending where other.site == request.site && Set(other.kinds).isSubset(of: Set(request.kinds)) {
                resolve(other, allow)
            }
        }
    }

    /// A page went away or navigated: its questions are answered "no".
    func cancel(for webView: WKWebView) {
        for request in pending where request.webView === webView || request.webView == nil {
            resolve(request, false)
        }
    }

    /// The request to show over this web view, if any.
    func request(for webView: WKWebView?) -> PermissionRequest? {
        guard let webView else { return nil }
        return pending.first { $0.webView === webView }
    }

    private func resolve(_ request: PermissionRequest, _ allowed: Bool) {
        pending.removeAll { $0.id == request.id }
        let finish = request.finish
        request.finish = nil
        finish?(allowed)
    }
}

// MARK: - WebKit hooks

/// What WebTab and DockPage forward from their WKUIDelegate / WKNavigationDelegate.
@MainActor
enum SitePermissionHooks {
    /// WKUIDelegate webView(_:decideMediaCapturePermissionsFor:initiatedBy:type:) (the async name of requestMediaCapturePermissionForOrigin)
    static func mediaCapture(_ webView: WKWebView, origin: WKSecurityOrigin, type: WKMediaCaptureType) async -> WKPermissionDecision {
        let kinds: [SitePermission]
        switch type {
        case .camera: kinds = [.camera]
        case .microphone: kinds = [.microphone]
        case .cameraAndMicrophone: kinds = [.camera, .microphone]
        @unknown default: kinds = [.camera, .microphone]
        }
        return await PermissionCenter.shared.decide(kinds, site: origin.host, webView: webView) ? .grant : .deny
    }

    /// The private WKUIDelegate geolocation callback (see the @objc method in WebTab).
    /// Without it WebKit on macOS refuses every location request.
    static func geolocation(_ webView: WKWebView, frame: WKFrameInfo, decisionHandler: @escaping (Bool) -> Void) {
        let origin = frame.securityOrigin.host
        let host: String? = origin.isEmpty ? webView.url?.host : origin
        Task { @MainActor in
            decisionHandler(await PermissionCenter.shared.decide([.location], site: host, webView: webView))
        }
    }

    /// WKNavigationDelegate didCommit for the main frame.
    static func didCommit(_ webView: WKWebView) {
        PermissionCenter.shared.cancel(for: webView)
        SiteZoom.apply(to: webView)
    }
}

// MARK: - Web notifications

/// WKWebView has no working `Notification` on macOS, so pages get a small stand-in that hands
/// notifications to Notification Center. Clicking one brings its tab to the front and fires the
/// page's onclick, which is what chat and mail apps rely on.
@MainActor
final class WebNotificationBridge: NSObject, WKScriptMessageHandlerWithReply, UNUserNotificationCenterDelegate {
    static let shared = WebNotificationBridge()
    private static let handlerName = "tabmapNotify"

    /// Set by BrowserStore: bring the tab (or dock app) that owns this web view to the front.
    var reveal: ((WKWebView) -> Void)?

    private var owners: [String: WeakWebView] = [:]   // notification id -> page
    private var askedSystem = false

    private struct WeakWebView { weak var webView: WKWebView? }

    private var canNotify: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    func install(in config: WKWebViewConfiguration) {
        let controller = config.userContentController
        controller.addScriptMessageHandler(self, contentWorld: .page, name: Self.handlerName)
        controller.addUserScript(WKUserScript(source: Self.script(), injectionTime: .atDocumentStart, forMainFrameOnly: false))
        if canNotify, UNUserNotificationCenter.current().delegate == nil {
            UNUserNotificationCenter.current().delegate = self
        }
    }

    /// Remembered answers are baked into the script so `Notification.permission` is right
    /// from the first line of the page; the page also asks once it loads, in case they changed.
    private static func script() -> String {
        var known: [String: String] = [:]
        for (site, record) in SiteSettingsStore.shared.sites {
            switch record.permissions[SitePermission.notifications.rawValue] {
            case .allow: known[site] = "granted"
            case .block: known[site] = "denied"
            default: break
            }
        }
        let json = (try? JSONSerialization.data(withJSONObject: known)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return notificationShim.replacingOccurrences(of: "__KNOWN__", with: json)
    }

    nonisolated func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                           replyHandler: @escaping (Any?, String?) -> Void) {
        MainActor.assumeIsolated {
            handle(message, reply: replyHandler)
        }
    }

    private func handle(_ message: WKScriptMessage, reply: @escaping (Any?, String?) -> Void) {
        guard let body = message.body as? [String: Any], let op = body["op"] as? String,
              let webView = message.webView else { reply(nil, "bad message"); return }
        let host = message.frameInfo.securityOrigin.host
        let site = SiteRules.siteKey(host: host)
        let store = SiteSettingsStore.shared

        func state() -> String {
            switch store.decision(.notifications, for: site) {
            case .allow: return "granted"
            case .block: return "denied"
            case .ask: return "default"
            }
        }

        switch op {
        case "state":
            reply(state(), nil)
        case "request":
            if state() != "default" { reply(state(), nil); return }
            Task { @MainActor in
                let allowed = await PermissionCenter.shared.decide([.notifications], site: host, webView: webView)
                if allowed { await self.askSystemIfNeeded() }
                // An unremembered "no" leaves it at "default" so the site can ask again later.
                reply(allowed ? "granted" : (store.decision(.notifications, for: site) == .block ? "denied" : "default"), nil)
            }
        case "show":
            guard state() == "granted", canNotify, let id = body["id"] as? String else { reply(false, nil); return }
            owners[id] = WeakWebView(webView: webView)
            let content = UNMutableNotificationContent()
            content.title = (body["title"] as? String) ?? site ?? "Tabmap"
            content.body = (body["body"] as? String) ?? ""
            content.subtitle = site ?? ""
            if (body["silent"] as? Bool) != true { content.sound = .default }
            content.userInfo = ["id": id]
            let tag = (body["tag"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            // A tag replaces the site's earlier notification with the same tag.
            let identifier = tag.map { "\(site ?? "")#\($0)" } ?? id
            if let tag { owners["\(site ?? "")#\(tag)"] = WeakWebView(webView: webView) }
            Task { @MainActor in
                await self.askSystemIfNeeded()
                do {
                    try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
                    reply(true, nil)
                } catch {
                    reply(false, nil)
                }
            }
        case "close":
            if let id = body["id"] as? String {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
                owners[id] = nil
            }
            reply(true, nil)
        default:
            reply(nil, "unknown op")
        }
    }

    private func askSystemIfNeeded() async {
        guard canNotify, !askedSystem else { return }
        askedSystem = true
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
    }

    // UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let id = response.notification.request.content.userInfo["id"] as? String
        let identifier = response.notification.request.identifier
        await MainActor.run {
            NSApp.activate(ignoringOtherApps: true)
            guard let webView = (id.flatMap { owners[$0]?.webView }) ?? owners[identifier]?.webView else { return }
            reveal?(webView)
            if let id {
                let escaped = id.replacingOccurrences(of: "'", with: "")
                webView.evaluateJavaScript("window.__tabmapNotificationClicked && window.__tabmapNotificationClicked('\(escaped)')")
            }
        }
    }
}

private let notificationShim = #"""
(() => {
  const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tabmapNotify;
  if (!handler) return;
  const post = (msg) => handler.postMessage(msg);
  const known = __KNOWN__;
  let host = (location.hostname || "").toLowerCase().replace(/\.$/, "");
  if (host.startsWith("www.") && host.length > 4) host = host.slice(4);
  let permission = known[host] || "default";
  const live = new Map();

  class Notification extends EventTarget {
    constructor(title, options = {}) {
      super();
      if (arguments.length === 0) throw new TypeError("Notification requires a title");
      this.title = String(title);
      this.body = options.body ? String(options.body) : "";
      this.tag = options.tag ? String(options.tag) : "";
      this.icon = options.icon ? String(options.icon) : "";
      this.data = options.data === undefined ? null : options.data;
      this.silent = !!options.silent;
      this.requireInteraction = !!options.requireInteraction;
      this.dir = options.dir || "auto";
      this.lang = options.lang || "";
      this.onclick = this.onshow = this.onclose = this.onerror = null;
      this._id = Math.random().toString(36).slice(2) + Date.now().toString(36);
      live.set(this._id, this);
      if (permission !== "granted") { setTimeout(() => this._fire("error"), 0); return; }
      post({ op: "show", id: this._id, title: this.title, body: this.body, tag: this.tag, silent: this.silent })
        .then((ok) => this._fire(ok ? "show" : "error"), () => this._fire("error"));
    }
    close() {
      if (!live.has(this._id)) return;
      live.delete(this._id);
      post({ op: "close", id: this._id }).catch(() => {});
      this._fire("close");
    }
    _fire(type) {
      const event = new Event(type, { cancelable: type === "click" });
      const handlerFn = this["on" + type];
      if (typeof handlerFn === "function") { try { handlerFn.call(this, event); } catch (e) { setTimeout(() => { throw e; }); } }
      this.dispatchEvent(event);
    }
    static get permission() { return permission; }
    static get maxActions() { return 0; }
    static requestPermission(callback) {
      return post({ op: "request" }).then((result) => {
        permission = result;
        if (typeof callback === "function") callback(result);
        return result;
      });
    }
  }

  Object.defineProperty(window, "Notification", { value: Notification, writable: true, configurable: true });
  Object.defineProperty(window, "__tabmapNotificationClicked", {
    value: (id) => { const n = live.get(id); if (n) { window.focus(); n._fire("click"); } },
    configurable: false, enumerable: false
  });

  // navigator.permissions.query({ name: "notifications" }) should agree with Notification.permission.
  if (navigator.permissions && navigator.permissions.query) {
    const query = navigator.permissions.query.bind(navigator.permissions);
    navigator.permissions.query = (descriptor) => {
      if (descriptor && (descriptor.name === "notifications" || descriptor.name === "push")) {
        const state = permission === "granted" ? "granted" : permission === "denied" ? "denied" : "prompt";
        return Promise.resolve({ name: descriptor.name, state, onchange: null,
          addEventListener() {}, removeEventListener() {}, dispatchEvent() { return false; } });
      }
      return query(descriptor);
    };
  }

  post({ op: "state" }).then((state) => { permission = state; }, () => {});
})();
"""#

// MARK: - Views

/// The question card, dropped from the top of the page that asked. Liquid Glass where available.
struct PermissionPromptOverlay: View {
    @ObservedObject private var center = PermissionCenter.shared
    /// The page in front (store.frontWebView). Questions from other pages wait their turn.
    let frontWebView: WKWebView?

    var body: some View {
        ZStack(alignment: .top) {
            if let request = center.request(for: frontWebView) {
                PermissionCard(request: request)
                    .padding(.top, 54)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .id(request.id)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: center.request(for: frontWebView)?.id)
    }
}

private struct PermissionCard: View {
    let request: PermissionRequest
    @State private var remember = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: request.symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 22)
                Text(request.question)
                    .font(.system(size: 13, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Toggle("Remember for this site", isOn: $remember)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 12)
                Button("Don't Allow") { PermissionCenter.shared.answer(request, allow: false, remember: remember) }
                    .keyboardShortcut(.cancelAction)
                Button("Allow") { PermissionCenter.shared.answer(request, allow: true, remember: remember) }
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 360)
        .modifier(SitePromptGlass())
    }
}

/// Liquid Glass on macOS 26, a material card before that.
struct SitePromptGlass: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    private func fallback(_ content: Content) -> some View {
        content
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.15)))
            .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
    }
}

/// The island button: a sliders icon, plus the zoom when the site is not at 100%.
/// Clicking opens the site panel.
struct SiteSettingsButton: View {
    @ObservedObject private var store = SiteSettingsStore.shared
    let webView: WKWebView?
    let url: URL?
    @State private var shown = false

    var body: some View {
        if let site = SiteRules.siteKey(for: url) {
            let zoom = store.zoom(for: site)
            Button { shown.toggle() } label: {
                HStack(spacing: 3) {
                    Image(systemName: hasAnything(site) ? "slider.horizontal.2.square" : "slider.horizontal.3")
                    if abs(zoom - 1) > 0.001 {
                        Text(SiteRules.zoomLabel(zoom))
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    }
                }
            }
            .help("Settings for \(site): zoom, camera, microphone, location, notifications")
            .popover(isPresented: $shown, arrowEdge: .bottom) {
                SitePanel(site: site, webView: webView)
            }
            .onReceive(NotificationCenter.default.publisher(for: .showSitePanel)) { _ in shown = true }
        }
    }

    /// View → Site Settings…: brings the island out and opens the panel for the page in front.
    static func openPanel() {
        let store = BrowserStore.shared
        guard SiteRules.siteKey(for: store.frontURL) != nil else { return }
        if store.overviewShown { store.overviewShown = false }
        store.chromeHover = true
        DispatchQueue.main.async { NotificationCenter.default.post(name: .showSitePanel, object: nil) }
    }

    private func hasAnything(_ site: String) -> Bool {
        !(store.sites[site]?.permissions.isEmpty ?? true)
    }
}

/// The per-site panel: zoom and the four permissions.
struct SitePanel: View {
    @ObservedObject private var store = SiteSettingsStore.shared
    let site: String
    let webView: WKWebView?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(site)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1).truncationMode(.middle)

            HStack(spacing: 8) {
                Label("Zoom", systemImage: "plus.magnifyingglass")
                Spacer()
                Button { SiteZoom.zoomOut(webView) } label: { Image(systemName: "minus") }
                    .help("Zoom out (⌘-)")
                Text(SiteRules.zoomLabel(store.zoom(for: site)))
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .frame(width: 44)
                Button { SiteZoom.zoomIn(webView) } label: { Image(systemName: "plus") }
                    .help("Zoom in (⌘+)")
                Button("Reset") { SiteZoom.reset(webView) }
                    .disabled(!store.hasOwnZoom(site))
                    .help("Actual size (⌘0)")
            }

            Divider()

            ForEach(SitePermission.allCases, id: \.self) { kind in
                HStack {
                    Label(kind.title, systemImage: kind.symbol)
                    Spacer()
                    Picker(kind.title, selection: Binding(
                        get: { store.decision(kind, for: site) },
                        set: { store.setDecision($0, kind, for: site) })) {
                        ForEach(SitePermissionDecision.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                }
            }

            if !(store.sites[site]?.isEmpty ?? true) {
                Divider()
                Button("Forget This Site") { store.forget(site) }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 12))
        .controlSize(.small)
        .padding(14)
        .frame(width: 290)
    }
}

/// Settings → Websites.
struct SiteSettingsSection: View {
    @ObservedObject private var store = SiteSettingsStore.shared

    var body: some View {
        Section("Websites") {
            Picker("Default page zoom", selection: $store.defaultZoom) {
                ForEach(SiteRules.zoomSteps, id: \.self) { Text(SiteRules.zoomLabel($0)).tag($0) }
            }
            Text("Each site remembers its own zoom (⌘+, ⌘-, ⌘0) and what you allowed it to use. Change one from the sliders button in the address bar.")
                .font(.system(size: 11)).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(store.sites.keys.sorted(), id: \.self) { site in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(site)
                        Text(summary(store.sites[site] ?? SiteRecord()))
                            .font(.system(size: 11)).foregroundColor(.secondary)
                    }
                    Spacer()
                    Button { store.forget(site) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("Forget everything about \(site)")
                }
            }
            if !store.sites.isEmpty {
                Button("Forget All Websites") { store.forgetAll() }
            }
        }
    }

    private func summary(_ record: SiteRecord) -> String {
        var parts: [String] = []
        if let zoom = record.zoom { parts.append("Zoom \(SiteRules.zoomLabel(zoom))") }
        for kind in SitePermission.allCases {
            if let decision = record.permissions[kind.rawValue] {
                parts.append("\(kind.title): \(decision == .allow ? "allowed" : "blocked")")
            }
        }
        return parts.joined(separator: " · ")
    }
}
