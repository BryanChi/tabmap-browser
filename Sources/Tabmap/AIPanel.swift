import AppKit
import Combine
import SwiftUI
import WebKit
import TabMapCore

// A floating panel inside the window that shows the person's own AI chat site (ChatGPT, Claude,
// Gemini...), signed in with their own account, so it costs nothing extra. Two small buttons are
// pinned just above the site's chat box: "Page" pastes the current page as context, "Lane" pastes
// every page in the current row. The panel shrinks to a bubble that can be dragged anywhere and
// stays above the page and the tab map.
//
// Hooks elsewhere: ContentView (AILayer on top), TabmapApp (View menu item), Shortcuts (.aiPanel),
// and one `AIPanel.shared.claims(event)` line in each event monitor that would otherwise take the
// panel's clicks, scrolls or keys (BrowserStore.handleOverviewKey, MapSelection, GestureNavigator,
// MapPull).

/// An AI chat site the panel can show.
struct AISite: Hashable, Identifiable {
    let name: String
    let url: URL
    var id: String { url.absoluteString }

    static let presets: [AISite] = [
        AISite(name: "ChatGPT", url: URL(string: "https://chatgpt.com/")!),
        AISite(name: "Claude", url: URL(string: "https://claude.ai/new")!),
        AISite(name: "Gemini", url: URL(string: "https://gemini.google.com/app")!),
        AISite(name: "Perplexity", url: URL(string: "https://www.perplexity.ai/")!),
        AISite(name: "Grok", url: URL(string: "https://grok.com/")!),
        AISite(name: "Copilot", url: URL(string: "https://copilot.microsoft.com/")!),
    ]

    static func named(for url: URL) -> String {
        if let preset = presets.first(where: { $0.url.host == url.host }) { return preset.name }
        return url.host?.replacingOccurrences(of: "www.", with: "") ?? url.absoluteString
    }
}

@MainActor
final class AIPanel: NSObject, ObservableObject {
    static let shared = AIPanel()

    enum Mode: String { case closed, open, bubble }

    @Published private(set) var mode: Mode
    /// The panel's frame in the window's content, top-left origin.
    @Published var frame: CGRect
    /// The bubble's centre in the window's content, top-left origin.
    @Published var bubbleCenter: CGPoint
    @Published private(set) var site: URL
    /// A short note shown at the bottom of the panel ("Copied, press ⌘V").
    @Published var note: String?
    /// The window content's size, reported by the layer, so frames can be kept on screen.
    var container: CGSize = .zero

    static let bubbleSize: CGFloat = 44
    /// Marks a frame never placed yet. A panel dragged partly off the left edge has a negative x
    /// too, so this has to be a value no drag can reach.
    static let unplaced: CGFloat = -100_000
    static let minSize = CGSize(width: 320, height: 300)
    private static let world = WKContentWorld.world(name: "TabmapAI")
    private static let handlerName = "tabmapAI"

    /// The panel shrinking into the bubble, or growing out of it. Nil when neither is on screen.
    struct Morph { var image: NSImage?; var siteName: String; var panel: CGRect; var bubble: CGPoint }
    @Published private(set) var morph: Morph?
    /// 0 is the panel, 1 the bubble. Animated; `AIMorphView` draws every step in between.
    @Published private(set) var morphT: CGFloat = 0
    /// The chat as it last looked, so the bubble can grow back into it.
    private var lastSnapshot: NSImage?
    private var morphToken = 0

    private var noteTask: Task<Void, Never>?
    private var popups: [NSWindow] = []

    private override init() {
        let defaults = UserDefaults.standard
        mode = Mode(rawValue: defaults.string(forKey: "aiPanel.mode") ?? "") ?? .closed
        let saved = NSRectFromString(defaults.string(forKey: "aiPanel.frame") ?? "")
        frame = saved.width < Self.minSize.width ? CGRect(x: Self.unplaced, y: 60, width: 420, height: 620) : saved
        let bubble = NSPointFromString(defaults.string(forKey: "aiPanel.bubble") ?? "")
        bubbleCenter = bubble == .zero ? CGPoint(x: Self.unplaced, y: Self.unplaced) : bubble
        site = defaults.url(forKey: "aiPanel.site") ?? AISite.presets[0].url
        pinned = defaults.bool(forKey: "aiPanel.pinned")
        chatURLs = defaults.dictionary(forKey: "aiPanel.chats") as? [String: String] ?? [:]
        super.init()
    }

    // MARK: Web view

    // Each lane has its own chat: tabs in one row are usually one piece of research, so the chat
    // follows you along the row, and a new row starts a fresh one. A chat's address is remembered
    // (chatgpt.com/c/…, claude.ai/chat/…), so a lane whose page was let go gets the same chat back.
    // Pinning keeps the chat on screen while you move between lanes.

    /// The chat on screen: "lane:<row id>", or "none" when there is no tab.
    @Published private(set) var chatKey = "none"
    @Published private(set) var pinned: Bool
    private var chats: [String: WKWebView] = [:]
    private var chatUse: [String] = []  // least recently used first
    private var chatURLs: [String: String]
    private var chatWatch: [String: NSKeyValueObservation] = [:]
    private var snapshots: [String: NSImage] = [:]
    private var mapWatch: AnyCancellable?
    private var overviewWatch: AnyCancellable?
    /// The panel was open when the map came up; it opens again when the map goes away.
    private var reopenAfterMap = false
    /// Live chats kept in memory; older ones are let go and reload from their address.
    private static let liveChats = 4

    /// The web view of the chat on screen, made when first shown.
    var webView: WKWebView { chat(for: chatKey) }

    /// Starts following the current lane. Called once the window is up.
    func start() {
        guard mapWatch == nil else { return }
        installFlickMonitor()
        if !pinned { chatKey = laneKey() } else { chatKey = UserDefaults.standard.string(forKey: "aiPanel.pinnedKey") ?? laneKey() }
        mapWatch = BrowserStore.shared.$map
            .map { _ in () }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.followLane() }
        // The tab map gets the whole window: the panel tucks into its bubble while it is up.
        overviewWatch = BrowserStore.shared.$overviewShown
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] shown in
                guard let self else { return }
                if shown, self.mode == .open {
                    self.reopenAfterMap = true
                    self.set(.bubble)
                } else if !shown, self.reopenAfterMap {
                    self.reopenAfterMap = false
                    if self.mode == .bubble { self.set(.open) }
                }
            }
    }

    private func laneKey() -> String {
        let map = BrowserStore.shared.map
        guard let id = map.activeTabID, let loc = map.locate(id) else { return "none" }
        return "lane:" + map.trails[loc.trail].id.uuidString
    }

    private func followLane() {
        guard !pinned else { return }
        let key = laneKey()
        guard key != chatKey else { return }
        chatKey = key
    }

    /// A fresh chat in place of the one on screen.
    func newChat() {
        chatURLs[chatKey] = nil
        saveChats()
        webView.load(URLRequest(url: site))
    }

    func togglePin() {
        pinned.toggle()
        UserDefaults.standard.set(pinned, forKey: "aiPanel.pinned")
        UserDefaults.standard.set(chatKey, forKey: "aiPanel.pinnedKey")
        if !pinned { followLane() }
    }

    private func chat(for key: String) -> WKWebView {
        if let view = chats[key] {
            chatUse.removeAll { $0 == key }
            chatUse.append(key)
            return view
        }
        let view = makeWebView()
        chats[key] = view
        chatUse.append(key)
        chatWatch[key] = view.observe(\.url) { [weak self] view, _ in
            Task { @MainActor in self?.remember(view.url, for: key) }
        }
        let saved = chatURLs[key].flatMap(URL.init(string:))
        view.load(URLRequest(url: saved ?? site))
        letGoOfOldChats()
        return view
    }

    private func remember(_ url: URL?, for key: String) {
        guard let url, url.scheme?.hasPrefix("http") == true, chatURLs[key] != url.absoluteString else { return }
        chatURLs[key] = url.absoluteString
        saveChats()
    }

    private func letGoOfOldChats() {
        while chats.count > Self.liveChats,
              let old = chatUse.first(where: { $0 != chatKey }) {
            chatUse.removeAll { $0 == old }
            chatWatch[old] = nil
            if let view = chats.removeValue(forKey: old) {
                view.stopLoading()
                view.removeFromSuperview()
            }
        }
    }

    private func saveChats() {
        // Only rows still in the map, so the list does not grow forever.
        let live = Set(BrowserStore.shared.map.trails.map { "lane:" + $0.id.uuidString })
        chatURLs = chatURLs.filter { live.contains($0.key) || $0.key == chatKey }
        if !PrivateWindow.isPrivate { UserDefaults.standard.set(chatURLs, forKey: "aiPanel.chats") }
    }

    private func makeWebView() -> WKWebView {
        let config = WebTab.makeConfiguration()
        let controller = config.userContentController
        controller.addUserScript(WKUserScript(source: Self.composerScript, injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true, in: Self.world))
        controller.add(WeakHandler(self), contentWorld: Self.world, name: Self.handlerName)
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        view.allowsMagnification = true
        view.setValue(false, forKey: "drawsBackground")
        return view
    }

    // MARK: Showing

    /// ⌘J: opens the panel, or tucks it into its bubble when it is already open.
    func toggle() {
        set(mode == .open ? .bubble : .open)
    }

    func set(_ new: Mode) {
        guard new != mode else { return }
        switch (mode, new) {
        case (.open, .bubble): Task { await shrink() }
        case (.bubble, .open): grow()
        default: withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) { mode = new }
        }
        UserDefaults.standard.set(new.rawValue, forKey: "aiPanel.mode")
        if new == .open {
            _ = webView
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.webView.window?.makeFirstResponder(self.webView)
            }
        } else if let window = webView.window,
                  (window.firstResponder as? NSView)?.isDescendant(of: webView) == true {
            BrowserStore.shared.focusPage()
        }
    }

    // MARK: Shrinking into the bubble and back

    private static let morphSpring = Animation.spring(response: 0.42, dampingFraction: 0.82)
    private static let morphDuration = 0.6

    private func currentMorph() -> Morph {
        Morph(image: snapshots[chatKey], siteName: AISite.named(for: site),
              panel: placedFrame(in: container), bubble: placedBubble(in: container))
    }

    private func withoutAnimation(_ change: () -> Void) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, change)
    }

    /// The panel, pictured as it is, shrinks and slides into the bubble's spot and becomes the bubble.
    private func shrink() async {
        if let image = try? await webView.takeSnapshot(configuration: nil) {
            lastSnapshot = image
            snapshots[chatKey] = image
        }
        guard mode == .open else { return }
        morphToken += 1
        let token = morphToken
        withoutAnimation {
            morph = currentMorph()
            morphT = 0
            mode = .bubble
        }
        DispatchQueue.main.async { withAnimation(Self.morphSpring) { self.morphT = 1 } }
        finishMorph(token)
    }

    /// The bubble grows back into the panel where it was, with the chat as it was left.
    private func grow() {
        morphToken += 1
        let token = morphToken
        withoutAnimation {
            morph = currentMorph()
            morphT = 1
            mode = .open
        }
        DispatchQueue.main.async { withAnimation(Self.morphSpring) { self.morphT = 0 } }
        finishMorph(token)
    }

    private func finishMorph(_ token: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.morphDuration) { [weak self] in
            guard let self, self.morphToken == token else { return }
            self.withoutAnimation { self.morph = nil }
        }
    }

    func choose(site url: URL) {
        site = url
        UserDefaults.standard.set(url, forKey: "aiPanel.site")
        webView.load(URLRequest(url: url))
    }

    func chooseCustomSite() {
        let alert = NSAlert()
        alert.messageText = "Open another AI site"
        alert.informativeText = "Type the address of the chat page."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = "https://"
        alert.accessoryView = field
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var text = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        if !text.contains("://") { text = "https://" + text }
        if let url = URL(string: text), url.host != nil { choose(site: url) }
    }

    // MARK: Flicks

    enum Corner { case topLeft, topRight, bottomLeft, bottomRight }

    private static let edge: CGFloat = 16
    private static let topEdge: CGFloat = 40  // clear of the window buttons and the island

    func cornerFrame(_ corner: Corner, in size: CGSize) -> CGRect {
        let f = placedFrame(in: size)
        let left = Self.edge, right = size.width - f.width - Self.edge
        let top = Self.topEdge, bottom = max(size.height - f.height - Self.edge, top)
        switch corner {
        case .topLeft: return CGRect(x: left, y: top, width: f.width, height: f.height)
        case .topRight: return CGRect(x: right, y: top, width: f.width, height: f.height)
        case .bottomLeft: return CGRect(x: left, y: bottom, width: f.width, height: f.height)
        case .bottomRight: return CGRect(x: right, y: bottom, width: f.width, height: f.height)
        }
    }

    /// A throw of the panel: `velocity` in points per second. Slow moves stay where they were let go.
    /// A quick one sends the panel to the corner it was heading for, and one toward the bottom right
    /// tucks it into the bubble there. Returns false for a throw too slow to count.
    @discardableResult
    func fling(velocity v: CGSize) -> Bool {
        let speed = hypot(v.width, v.height)
        guard speed > 700 else { return false }
        let size = container
        // Where the throw would carry the panel, and the corner nearest to that.
        let f = placedFrame(in: size)
        let carry: CGFloat = 0.25
        let mid = CGPoint(x: f.midX + v.width * carry, y: f.midY + v.height * carry)
        let right = abs(v.width) > speed * 0.25 ? v.width > 0 : mid.x > size.width / 2
        let down = abs(v.height) > speed * 0.25 ? v.height > 0 : mid.y > size.height / 2
        if right && down && v.width > 0 && v.height > 0 {
            let r = Self.bubbleSize / 2 + 6
            bubbleCenter = CGPoint(x: size.width - r - 12, y: size.height - r - 12)
            saveFrames()
            set(.bubble)
            return true
        }
        let corner: Corner = down ? (right ? .bottomRight : .bottomLeft) : (right ? .topRight : .topLeft)
        withAnimation(.spring(response: 0.38, dampingFraction: 0.78)) { frame = cornerFrame(corner, in: size) }
        saveFrames()
        return true
    }

    // Two-finger flicks anywhere on the panel. A diagonal flick throws the panel to the corner it
    // points at (down-right tucks it into the bubble); straight up-and-down scrolling still scrolls
    // the chat, and sideways still goes back and forward. On the header strip any direction counts.

    private enum SwipeCall { case undecided, flick, scroll }
    private var swipeCall = SwipeCall.scroll
    private var swipeSum = CGSize.zero
    private var swipeStart = Date()
    private var swallowMomentum = false
    private var flickMonitor: Any?

    private func installFlickMonitor() {
        guard flickMonitor == nil else { return }
        flickMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self else { return event }
            return self.handleFlick(event) ? nil : event
        }
    }

    /// True when the event is part of a flick and the chat should not see it.
    private func handleFlick(_ event: NSEvent) -> Bool {
        if !event.momentumPhase.isEmpty { return swallowMomentum }
        guard !event.phase.isEmpty else { return false }  // a mouse wheel just scrolls
        if event.phase.contains(.began) || event.phase.contains(.mayBegin) {
            swallowMomentum = false
            swipeSum = .zero
            swipeStart = Date()
            // Posted scroll events carry no window; their location is then on the screen.
            guard mode == .open, let window = BrowserStore.shared.window, (event.window ?? window) === window,
                  let content = window.contentView else { swipeCall = .scroll; return false }
            let p = event.window == nil ? window.convertPoint(fromScreen: event.locationInWindow) : event.locationInWindow
            let point = CGPoint(x: p.x, y: content.bounds.height - p.y)
            let f = placedFrame(in: content.bounds.size)
            guard f.contains(point) else { swipeCall = .scroll; return false }
            swipeCall = point.y < f.minY + 28 ? .flick : .undecided
            return swipeCall == .flick
        }
        guard swipeCall != .scroll else { return false }
        // The way the fingers moved, whichever scrolling direction is set.
        let natural: CGFloat = event.isDirectionInvertedFromDevice ? 1 : -1
        swipeSum.width += event.scrollingDeltaX * natural
        swipeSum.height += event.scrollingDeltaY * natural
        if swipeCall == .undecided {
            let x = abs(swipeSum.width), y = abs(swipeSum.height)
            guard max(x, y) > 24 else { return false }
            // Quick and at least 25° off straight (a diagonal): a flick. Anything else: the chat's.
            let quick = Date().timeIntervalSince(swipeStart) < 0.18
            swipeCall = quick && min(x, y) > max(x, y) * 0.47 ? .flick : .scroll
            if swipeCall == .scroll { return false }
        }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            let dt = max(Date().timeIntervalSince(swipeStart), 0.05)
            swallowMomentum = true
            swipeCall = .scroll
            fling(velocity: CGSize(width: swipeSum.width / dt * 2.2, height: swipeSum.height / dt * 2.2))
        }
        return true
    }

    func saveFrames() {
        UserDefaults.standard.set(NSStringFromRect(frame), forKey: "aiPanel.frame")
        UserDefaults.standard.set(NSStringFromPoint(bubbleCenter), forKey: "aiPanel.bubble")
    }

    /// The panel's frame kept inside the window, placed at the right edge the first time.
    func placedFrame(in size: CGSize) -> CGRect {
        var f = frame
        if f.minX == Self.unplaced { f.origin.x = size.width - f.width - 16 }
        f.size.width = min(max(f.width, Self.minSize.width), max(size.width - 16, Self.minSize.width))
        f.size.height = min(max(f.height, Self.minSize.height), max(size.height - 16, Self.minSize.height))
        f.origin.x = min(max(f.minX, 8 - f.width + 80), size.width - 80)
        f.origin.y = min(max(f.minY, 0), size.height - 40)
        return f
    }

    func placedBubble(in size: CGSize) -> CGPoint {
        let r = Self.bubbleSize / 2 + 6
        var c = bubbleCenter
        if c.x == Self.unplaced { c = CGPoint(x: size.width - r - 12, y: size.height - r - 70) }
        c.x = min(max(c.x, r), max(size.width - r, r))
        c.y = min(max(c.y, r), max(size.height - r, r))
        return c
    }

    // MARK: Events

    /// True when `event` belongs to the panel or its bubble, so the map, gestures and overview keys
    /// leave it alone.
    func claims(_ event: NSEvent) -> Bool {
        guard mode != .closed, let window = BrowserStore.shared.window, event.window === window,
              let content = window.contentView else { return false }
        if event.type == .keyDown {
            return mode == .open && (window.firstResponder as? NSView)?.isDescendant(of: webView) == true
        }
        let inside = contains(event, content: content)
        // A trackpad scroll belongs to wherever it began, so a swipe that started on the page and
        // crosses the panel keeps going, and one that started in the panel stays there.
        if event.type == .scrollWheel {
            if event.phase.contains(.began) || event.phase.contains(.mayBegin) { scrollOwned = inside }
            else if !event.phase.isEmpty || !event.momentumPhase.isEmpty { return scrollOwned }
        }
        return inside
    }

    private var scrollOwned = false

    private func contains(_ event: NSEvent, content: NSView) -> Bool {
        let p = event.locationInWindow
        let point = CGPoint(x: p.x, y: content.bounds.height - p.y)
        switch mode {
        case .open:
            return placedFrame(in: content.bounds.size).contains(point)
        case .bubble:
            let c = placedBubble(in: content.bounds.size)
            return hypot(point.x - c.x, point.y - c.y) <= Self.bubbleSize / 2 + 4
        case .closed:
            return false
        }
    }

    // MARK: Context

    enum Scope: String { case page, lane }

    /// What gets added: a file name for the chip the chat site shows, and the text inside.
    private struct Context { var name: String; var kind: String; var label: String; var text: String }

    /// Gathers the page or the row and hands it to the chat as a small text file, which the site
    /// shows as its own attachment chip. Sites that take no files get the text in the chat box.
    func add(_ scope: Scope) {
        Task { @MainActor in
            let context: Context?
            switch scope {
            case .page: context = await pageContext()
            case .lane: context = await laneContext()
            }
            defer { Task { _ = try? await webView.evaluateJavaScript("window.__tabmapDone && __tabmapDone()", in: nil, contentWorld: Self.world) } }
            guard let context else { show(note: "No page to add"); return }
            if await attach(context) { Self.log("\(scope): attached as a file"); return }
            if await stage(context) { Self.log("\(scope): staged as a chip"); return }
            Self.log("\(scope): chip failed, text put in the box")
            await insert(context.text)
        }
    }

    /// How each AI site takes a file ("paste", "drop", "input"), or "text" for one that took none,
    /// learnt the first time so later adds go straight to what works. "text" is tried again a day on,
    /// in case the person has since signed in.
    private var attachWays: [String: String] = UserDefaults.standard.dictionary(forKey: "aiPanel.attachWays") as? [String: String] ?? [:]

    /// A short trail of what the panel did, in ~/Library/Logs/Tabmap/ai-panel.log, for tracking down
    /// site-specific trouble.
    static func log(_ text: String) {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Tabmap")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("ai-panel.log")
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(text)\n"
        if let handle = try? FileHandle(forWritingTo: file) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: file)
        }
    }

    private func attach(_ context: Context) async -> Bool {
        let host = webView.url?.host ?? ""
        let known = attachWays[host]
        if let known, known.hasPrefix("text@"),
           let when = Double(known.dropFirst(5)), Date().timeIntervalSince1970 - when < 86_400 { return false }
        let only = known.flatMap { $0.hasPrefix("text@") ? nil : $0 }
        let result = try? await webView.callAsyncJavaScript(
            "return window.__tabmapAttach ? await window.__tabmapAttach(name, text, only) : false",
            arguments: ["name": context.name, "text": context.text, "only": only ?? NSNull()],
            in: nil, contentWorld: Self.world)
        let answer = result as? String
        let way = answer == "unsure" ? nil : answer
        // A way that used to work and now does not is forgotten, so the next add looks again.
        if answer != "unsure" {
            attachWays[host] = way ?? (only == nil ? "text@\(Date().timeIntervalSince1970)" : nil)
            UserDefaults.standard.set(attachWays, forKey: "aiPanel.attachWays")
        }
        guard way != nil else { return false }
        webView.window?.makeFirstResponder(webView)
        return true
    }

    /// A file name that reads well on a chip: "Page – Title.md".
    private static func fileName(_ kind: String, _ title: String) -> String {
        var clean = title.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")).joined(separator: " ")
        clean = clean.split(separator: " ").joined(separator: " ")
        if clean.count > 48 { clean = String(clean.prefix(47)).trimmingCharacters(in: .whitespaces) + "…" }
        return clean.isEmpty ? "\(kind).md" : "\(kind) – \(clean).md"
    }

    /// Holds the context as a chip above the chat box; its text goes into the message only when it is
    /// sent, so the box stays clean while the question is typed.
    private func stage(_ context: Context) async -> Bool {
        var result: Any?
        do {
            result = try await webView.callAsyncJavaScript(
                "return window.__tabmapStage ? window.__tabmapStage(kind, label, text) : 'no script'",
                arguments: ["kind": context.kind, "label": context.label, "text": context.text],
                in: nil, contentWorld: Self.world)
        } catch {
            Self.log("stage threw: \(error)")
        }
        guard (result as? Bool) == true else {
            Self.log("stage returned \(String(describing: result))")
            return false
        }
        webView.window?.makeFirstResponder(webView)
        return true
    }

    private func insert(_ text: String) async {
        let result = try? await webView.callAsyncJavaScript(
            "return window.__tabmapInsert ? window.__tabmapInsert(text) : false",
            arguments: ["text": text], in: nil, contentWorld: Self.world)
        if (result as? Bool) == true {
            webView.window?.makeFirstResponder(webView)
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        show(note: "Copied. Click the chat box and press ⌘V.")
    }

    func show(note text: String) {
        noteTask?.cancel()
        withAnimation { note = text }
        noteTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation { self?.note = nil }
        }
    }

    private struct Extract { var title: String; var url: String; var selection: String; var text: String }

    private static let extractScript = """
    (() => {
      const selection = String(getSelection() || '').trim();
      const pick = ['article', '#mw-content-text', 'main', '[role=main]']
        .map(s => document.querySelector(s)).find(e => e && e.innerText && e.innerText.length > 600);
      const root = (pick && pick.innerText && pick.innerText.length > 600) ? pick : document.body;
      const text = (root ? root.innerText : '').replace(/[ \\t]+\\n/g, '\\n').replace(/\\n{3,}/g, '\\n\\n').trim();
      return [document.title || '', location.href, selection, text];
    })()
    """

    private func extract(_ webView: WKWebView) async -> Extract? {
        guard let parts = try? await webView.evaluateJavaScript(Self.extractScript, in: nil, contentWorld: Self.world)
                as? [String], parts.count == 4 else { return nil }
        return Extract(title: parts[0], url: parts[1], selection: parts[2], text: parts[3])
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "\n[…cut, \(text.count - limit) more characters]"
    }

    private func pageContext() async -> Context? {
        let store = BrowserStore.shared
        guard let view = store.frontWebView, let url = view.url, url.scheme?.hasPrefix("http") == true || url.isFileURL
        else { return nil }
        let page = await extract(view)
        let title = (page?.title.isEmpty == false ? page?.title : view.title) ?? url.absoluteString
        var out = "# \(title)\n\(url.absoluteString)\n\nThe web page I'm looking at.\n"
        if let page, !page.selection.isEmpty {
            out += "\n## The part I selected\n\n\(Self.clip(page.selection, 8_000))\n"
        }
        if let page, !page.text.isEmpty {
            out += "\n## Page text\n\n\(Self.clip(page.text, 30_000))\n"
        }
        return Context(name: Self.fileName("Page", title), kind: "page", label: title, text: out)
    }

    private func laneContext() async -> Context? {
        let store = BrowserStore.shared
        guard let active = store.map.activeTabID, let loc = store.map.locate(active) else { return await pageContext() }
        let trail = store.map.trails[loc.trail]
        let tabs = trail.tabs.filter { !$0.isClosed && $0.url != nil }
        guard !tabs.isEmpty else { return nil }
        let each = max(2_500, 40_000 / tabs.count)
        let name = trail.name.map { " \"\($0)\"" } ?? ""
        var out = "# \(trail.name ?? "Browser row")\n\nThe \(tabs.count) pages open in my current browser row\(name), left to right.\n"
        for (i, tab) in tabs.enumerated() {
            out += "\n## \(i + 1). \(tab.displayTitle)\(tab.id == active ? " (the one I'm on)" : "")\n"
            out += "\(tab.url?.absoluteString ?? "")\n"
            if let view = store.page(for: tab.id)?.webView, let page = await extract(view), !page.text.isEmpty {
                out += "\n\(Self.clip(page.text, each))\n"
            } else {
                out += "(Not loaded right now: title and address only.)\n"
            }
        }
        let label = trail.name ?? tabs.first(where: { $0.id == active })?.displayTitle ?? tabs[0].displayTitle
        return Context(name: Self.fileName("Lane", "\(label) (\(tabs.count) pages)"), kind: "lane",
                       label: "\(label) · \(tabs.count) pages", text: out)
    }

    // MARK: Script in the AI site

    /// Pins the Page and Lane buttons above the chat box and puts text into it on request.
    /// Runs in its own content world, so the site's scripts cannot see or change it.
    private static let composerScript = """
    (() => {
      if (window.__tabmapInsert) return;
      const log = (text) => { try { window.webkit.messageHandlers.\(handlerName).postMessage({ log: String(text) }); } catch (_) {} };
      try {
      const visible = e => {
        const r = e.getBoundingClientRect();
        if (r.width < 120 || r.height < 14 || r.bottom < 0 || r.top > innerHeight) return false;
        const s = getComputedStyle(e);
        return s.visibility !== 'hidden' && s.display !== 'none' && s.opacity !== '0';
      };
      const editable = e => e && (e.tagName === 'TEXTAREA' || e.isContentEditable);
      const known = ['#prompt-textarea', 'div.ProseMirror[contenteditable="true"]',
        'rich-textarea [contenteditable="true"]', '.ql-editor[contenteditable="true"]',
        '[contenteditable="true"][role="textbox"]', 'textarea[placeholder]', 'textarea', '[contenteditable="true"]'];
      const composer = () => {
        const a = document.activeElement;
        if (editable(a) && visible(a)) return a.isContentEditable ? (a.closest('[contenteditable="true"]') || a) : a;
        for (const s of known) {
          const list = [...document.querySelectorAll(s)].filter(visible);
          if (list.length) return list.sort((x, y) => y.getBoundingClientRect().bottom - x.getBoundingClientRect().bottom)[0];
        }
        return null;
      };

      window.__tabmapInsert = (text) => {
        const el = composer();
        if (!el) return false;
        el.focus();
        if (el.tagName === 'TEXTAREA') {
          const set = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value').set;
          const a = el.selectionStart ?? el.value.length, b = el.selectionEnd ?? a;
          set.call(el, el.value.slice(0, a) + text + el.value.slice(b));
          el.selectionStart = el.selectionEnd = a + text.length;
          el.dispatchEvent(new Event('input', { bubbles: true }));
          return true;
        }
        const sel = getSelection();
        if (!sel.rangeCount || !el.contains(sel.anchorNode)) {
          const r = document.createRange();
          r.selectNodeContents(el); r.collapse(false);
          sel.removeAllRanges(); sel.addRange(r);
        }
        // A paste first: chat sites handle it themselves (long text may become an attachment).
        try {
          const data = new DataTransfer();
          data.setData('text/plain', text);
          const ev = new ClipboardEvent('paste', { clipboardData: data, bubbles: true, cancelable: true });
          el.dispatchEvent(ev);
          if (ev.defaultPrevented) return true;
        } catch (_) {}
        return document.execCommand('insertText', false, text);
      };

      // The context as a text file, the way a person would drop one in: pasted, then dropped, then
      // through the site's own file picker. Each try waits to see the file's name show up on the
      // page (the site's attachment chip) before calling it done.
      window.__tabmapAttach = async (name, text, only) => {
        const el = composer();
        if (!el) return false;
        const stem = name.replace(/\\.md$/, '').slice(0, 14);
        const count = () => {
          let n = (document.body.innerText.split(stem).length - 1);
          for (const e of document.querySelectorAll('[title],[aria-label]'))
            if ((e.getAttribute('title') || '').includes(stem) || (e.getAttribute('aria-label') || '').includes(stem)) n++;
          return n;
        };
        const before = count();
        const files = () => { const d = new DataTransfer(); d.items.add(new File([text], name, { type: 'text/markdown' })); return d; };
        const shown = async (ms) => {
          for (let t = 0; t < ms; t += 100) { await new Promise(r => setTimeout(r, 100)); if (count() > before) return true; }
          return false;
        };
        // A site that takes the file cancels the event's default; one that ignores it does not, and
        // then the next way is tried at once instead of after a wait. Only a file whose chip shows
        // counts; a cancelled paste with no chip is "unsure", which gets the text instead and is not
        // remembered as the site's way.
        let unsure = false;
        const taken = async (ev) => {
          if (!ev.defaultPrevented) return count() > before;
          if (await shown(800)) return true;
          unsure = true;
          return false;
        };
        el.focus();
        if (!only || only === 'paste') try {
          const ev = new ClipboardEvent('paste', { clipboardData: files(), bubbles: true, cancelable: true });
          el.dispatchEvent(ev);
          if (await taken(ev)) return 'paste';
          if (unsure) return 'unsure';
        } catch (_) {}
        if (!only || only === 'drop') try {
          const r = frameOf(el).getBoundingClientRect();
          const x = r.left + r.width / 2, y = r.top + r.height / 2;
          const target = document.elementFromPoint(x, y) || el;
          const data = files();
          const opts = { dataTransfer: data, bubbles: true, cancelable: true, clientX: x, clientY: y };
          target.dispatchEvent(new DragEvent('dragenter', opts));
          target.dispatchEvent(new DragEvent('dragover', opts));
          const drop = new DragEvent('drop', opts);
          target.dispatchEvent(drop);
          // Many pages cancel every drop just to keep the browser from opening the file, so a drop
          // only counts once its chip shows.
          if (drop.defaultPrevented && await shown(only ? 1500 : 700)) return 'drop';
        } catch (_) {}
        const input = [...document.querySelectorAll('input[type=file]')]
          .find(i => !i.accept || /text|plain|markdown|\\.md|\\.txt|\\*/.test(i.accept));
        if (input && (!only || only === 'input')) {
          try {
            input.files = files().files;
            input.dispatchEvent(new Event('change', { bubbles: true }));
            if (await shown(only ? 1500 : 700)) return 'input';
          } catch (_) {}
        }
        return false;
      };

      const host = document.createElement('div');
      host.style.cssText = 'position:fixed;z-index:2147483647;top:0;left:0;display:none;';
      const root = host.attachShadow({ mode: 'closed' });
      // Built node by node: signed-in Google and OpenAI pages forbid HTML strings (Trusted Types),
      // and a single throw there would leave no buttons at all.
      const SVG = 'http://www.w3.org/2000/svg';
      const make = (tag, attrs = {}, kids = [], ns) => {
        const e = ns ? document.createElementNS(ns, tag) : document.createElement(tag);
        for (const [k, v] of Object.entries(attrs)) e.setAttribute(k, v);
        for (const kid of kids) e.append(kid);
        return e;
      };
      const icon = (kind) => make('svg', { viewBox: '0 0 16 16', fill: 'none', stroke: 'currentColor', 'stroke-width': '1.5' },
        kind === 'page'
          ? [make('path', { d: 'M4 1.75h5l3 3v9.5H4z' }, [], SVG), make('path', { d: 'M8 7v5M5.5 9.5h5' }, [], SVG)]
          : [1, 6, 11].map(x => make('rect', { x, y: '4.5', width: '4', height: '7', rx: '1' }, [], SVG)), SVG);
      const style = document.createElement('style');
      style.textContent = `
          .bar { display:flex; gap:4px; padding:3px; border-radius:9px;
                 background:rgba(250,250,250,.86); box-shadow:0 1px 4px rgba(0,0,0,.14), 0 0 0 .5px rgba(0,0,0,.12);
                 -webkit-backdrop-filter:blur(12px); font:500 11.5px -apple-system, system-ui, sans-serif; }
          button { all:unset; cursor:default; padding:3px 9px 3px 7px; border-radius:6px; color:#333;
                   display:flex; align-items:center; gap:4px; }
          button:hover { background:rgba(0,0,0,.07); }
          button:active { background:rgba(0,0,0,.13); }
          button.busy { opacity:.45; }
          svg { width:12px; height:12px; flex:none; }
          .chips { display:none; gap:4px; padding-left:4px; margin-left:2px; border-left:.5px solid rgba(128,128,128,.35); }
          .chip { display:flex; align-items:center; gap:4px; padding:2px 3px 2px 7px; border-radius:6px;
                  background:rgba(10,132,255,.13); color:#0a64d0; max-width:190px; }
          .chip .label { overflow:hidden; white-space:nowrap; text-overflow:ellipsis; }
          .chip .x { padding:0 4px; border-radius:4px; font-size:13px; line-height:14px; color:inherit; opacity:.7; }
          .chip .x:hover { opacity:1; background:rgba(10,132,255,.18); }
          @media (prefers-color-scheme: dark) {
            .bar { background:rgba(46,46,48,.86); box-shadow:0 1px 4px rgba(0,0,0,.4), 0 0 0 .5px rgba(255,255,255,.12); }
            button { color:#e6e6e6; } button:hover { background:rgba(255,255,255,.1); }
            .chip { background:rgba(10,132,255,.24); color:#7cb8ff; }
          }
        `;
      root.append(style, make('div', { class: 'bar' }, [
        make('button', { 'data-scope': 'page', title: "Add the page you're looking at to the chat" }, [icon('page'), 'Page']),
        make('button', { 'data-scope': 'lane', title: 'Add every page in this row to the chat' }, [icon('lane'), 'Lane']),
        make('div', { class: 'chips' }),
      ]));
      for (const b of root.querySelectorAll('button[data-scope]')) {
        // Keep the caret where it is in the chat box.
        b.addEventListener('mousedown', e => e.preventDefault());
        b.addEventListener('click', e => {
          e.preventDefault(); e.stopPropagation();
          if (b.classList.contains('busy')) return;
          b.classList.add('busy');
          window.webkit.messageHandlers.\(handlerName).postMessage({ add: b.dataset.scope });
        });
      }
      document.documentElement.appendChild(host);

      // Context waiting for the message: shown as chips, put into the chat box only on send.
      const staged = [];
      const chips = root.querySelector('.chips');
      const renderChips = () => {
        chips.replaceChildren();
        chips.style.display = staged.length ? 'flex' : 'none';
        staged.forEach((item, i) => {
          const x = make('button', { class: 'x', title: 'Remove' }, ['×']);
          const chip = make('span', { class: 'chip', title: item.label }, [icon(item.kind), make('span', { class: 'label' }, [item.label]), x]);
          x.addEventListener('mousedown', e => e.preventDefault());
          x.addEventListener('click', e => { e.preventDefault(); e.stopPropagation(); staged.splice(i, 1); renderChips(); });
          chips.appendChild(chip);
        });
        place();
      };
      window.__tabmapStage = (kind, label, text) => {
        log('stage ' + kind + ', chat box ' + (composer() ? 'found' : 'not found') + ', bar ' + host.style.display);
        if (!composer()) return false;
        const same = staged.findIndex(s => s.kind === kind && s.label === label);
        if (same >= 0) staged.splice(same, 1);
        staged.push({ kind, label, text });
        renderChips();
        return true;
      };

      const sendButton = () => {
        const el = composer();
        const scope = el ? (el.closest('form') || frameOf(el)) : null;
        const sels = ['[data-testid="send-button"]', 'button[aria-label*="send" i]', 'button[type="submit"]',
                      'button[aria-label*="submit" i]'];
        for (const s of sels) {
          const b = (scope && scope.querySelector(s)) || document.querySelector(s);
          if (b) return b;
        }
        return null;
      };
      // Puts the staged context after what was typed, without a paste, so no site turns it into an
      // attachment that would still be loading when the message goes. After, not before: sites that
      // clip long messages then still show the question.
      const putLast = (el, text) => {
        el.focus();
        if (el.tagName === 'TEXTAREA') {
          const set = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value').set;
          set.call(el, el.value.replace(/\\s+$/, '') + text);
          el.dispatchEvent(new Event('input', { bubbles: true }));
          return;
        }
        const sel = getSelection(), r = document.createRange();
        r.selectNodeContents(el); r.collapse(false);
        sel.removeAllRanges(); sel.addRange(r);
        document.execCommand('insertText', false, text);
      };
      let releasing = false;
      const sendWithContext = (resend) => {
        const el = composer();
        if (!el || !staged.length) return false;
        // Each piece is wrapped in markers, so once sent the chat can show a chip in its place.
        const text = staged.map(s => OPEN + s.kind + ': ' + s.label.replace(/[⟦⟧]/g, '') + '⟧\\n' + s.text.trim() + '\\n' + CLOSE)
          .map(piece => '\\n\\n' + piece).join('');
        staged.length = 0;
        renderChips();
        putLast(el, text);
        // Give the site a moment to take in the new text, then send as the person asked.
        setTimeout(() => {
          releasing = true;
          try { resend(el); } finally { setTimeout(() => { releasing = false; }, 0); }
        }, 200);
        return true;
      };
      addEventListener('keydown', e => {
        if (releasing || !staged.length || e.key !== 'Enter' || e.shiftKey || e.altKey || e.isComposing) return;
        const el = composer();
        if (!el || !(el === e.target || el.contains(e.target))) return;
        e.preventDefault(); e.stopImmediatePropagation();
        sendWithContext(el => {
          const b = sendButton();
          if (b && !b.disabled) b.click();
          else el.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13,
                                                               bubbles: true, cancelable: true }));
        });
      }, true);
      addEventListener('click', e => {
        if (releasing || !staged.length) return;
        const b = sendButton();
        if (!b || !(b === e.target || b.contains(e.target))) return;
        e.preventDefault(); e.stopImmediatePropagation();
        sendWithContext(() => b.click());
      }, true);

      window.__tabmapDone = () => root.querySelectorAll('button[data-scope]').forEach(b => b.classList.remove('busy'));

      // The chat box's visible frame: the outermost box around it, short of half the page, that
      // draws something (a fill, a border or round corners).
      const frameOf = el => {
        let best = el;
        for (let e = el.parentElement; e && e !== document.body; e = e.parentElement) {
          const r = e.getBoundingClientRect();
          if (r.height > innerHeight * 0.45) break;
          const s = getComputedStyle(e);
          const fill = s.backgroundColor !== 'rgba(0, 0, 0, 0)' && s.backgroundColor !== 'transparent';
          const edge = s.borderTopStyle !== 'none' && parseFloat(s.borderTopWidth) > 0;
          if (fill || edge || parseFloat(s.borderTopLeftRadius) > 6) best = e;
        }
        return best;
      };
      const place = () => {
        if (!host.isConnected) document.documentElement.appendChild(host);
        const el = composer();
        if (!el) { host.style.display = 'none'; return; }
        const r = frameOf(el).getBoundingClientRect();
        host.style.display = 'block';
        const h = host.offsetHeight || 28, w = host.offsetWidth || 140;
        let top = r.top - h - 6;
        if (top < 4) top = r.bottom + 6;
        host.style.top = Math.round(top) + 'px';
        host.style.left = Math.round(Math.max(4, Math.min(r.left + 10, innerWidth - w - 4))) + 'px';
      };

      // Sent messages: the context between the markers is hidden and a chip stands in for it, so
      // the conversation shows only what was typed by hand. The AI still read all of it.
      const OPEN = '⟦tabmap ', CLOSE = '⟦/tabmap⟧';
      const sentChip = (kind, label) => {
        const chip = document.createElement('span');
        chip.setAttribute('data-tabmap-chip', '');
        const shadow = chip.attachShadow({ mode: 'closed' });
        const style = document.createElement('style');
        style.textContent = `
          :host { display:inline-block; vertical-align:middle; margin:2px 6px 6px 0; }
          span { display:inline-flex; align-items:center; gap:5px; padding:3px 9px 3px 7px; border-radius:7px;
                 background:rgba(10,132,255,.14); color:#0a64d0; font:500 12px -apple-system, system-ui, sans-serif;
                 max-width:260px; white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
          svg { width:12px; height:12px; flex:none; }
          @media (prefers-color-scheme: dark) { span { background:rgba(10,132,255,.24); color:#7cb8ff; } }`;
        const body = document.createElement('span');
        body.title = label;
        body.append(icon(kind === 'lane' ? 'lane' : 'page'), label);
        shadow.append(style, body);
        return chip;
      };
      const tidy = () => {
        const box = composer();
        const walk = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
        const starts = [];
        for (let n = walk.nextNode(); n; n = walk.nextNode()) {
          if (n.nodeValue.includes(OPEN) && !(box && box.contains(n)) && !n.parentElement.closest('[data-tabmap-hidden]'))
            starts.push(n);
        }
        for (const start of starts) {
          // Find the closing marker in the text that follows.
          const after = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
          after.currentNode = start;
          let end = start, endAt = start.nodeValue.indexOf(CLOSE, start.nodeValue.indexOf(OPEN));
          while (endAt < 0) {
            end = after.nextNode();
            // Another opening marker first means this copy was cut short (some sites keep a shortened
            // copy of the message for screen readers): leave it, rather than hide the next one too.
            if (!end || (box && box.contains(end)) || end.nodeValue.includes(OPEN)) { end = null; break; }
            endAt = end.nodeValue.indexOf(CLOSE);
          }
          if (!end || endAt < 0) continue;
          const from = start.nodeValue.indexOf(OPEN);
          // The label sits between the opening marker and its closing bracket.
          let head = start.nodeValue.slice(from + OPEN.length);
          const close = head.indexOf('⟧');
          head = close >= 0 ? head.slice(0, close) : head;
          const colon = head.indexOf(':');
          const kind = colon > 0 ? head.slice(0, colon).trim() : 'page';
          const label = colon > 0 ? head.slice(colon + 1).trim() : head.trim();
          const range = document.createRange();
          range.setStart(start, from);
          range.setEnd(end, endAt + CLOSE.length);
          // Every text node in the range, split at the ends so only the context is hidden.
          const nodes = [];
          const inner = document.createTreeWalker(range.commonAncestorContainer.nodeType === 3
            ? range.commonAncestorContainer.parentNode : range.commonAncestorContainer, NodeFilter.SHOW_TEXT);
          for (let n = inner.nextNode(); n; n = inner.nextNode()) if (range.intersectsNode(n)) nodes.push(n);
          const blocks = new Set();
          let first = null;
          nodes.forEach((n, i) => {
            let piece = n;
            if (n === end && endAt + CLOSE.length < n.nodeValue.length) n.splitText(endAt + CLOSE.length);
            if (n === start && from > 0) piece = n.splitText(from);
            const hide = document.createElement('span');
            hide.setAttribute('data-tabmap-hidden', '');
            hide.hidden = true;
            piece.parentNode.insertBefore(hide, piece);
            hide.appendChild(piece);
            if (!first) first = hide;
            for (let b = hide.parentElement; b && b !== range.commonAncestorContainer; b = b.parentElement) {
              if (/^(P|DIV|LI|PRE|H[1-6]|BLOCKQUOTE|UL|OL)$/.test(b.tagName)) blocks.add(b);
            }
          });
          // Paragraphs left holding nothing but hidden context go too, so no blank lines are left.
          for (const b of blocks) {
            const shown = [...b.childNodes].some(c => !(c.nodeType === 1 && (c.hasAttribute('data-tabmap-hidden') || c.hidden || c.tagName === 'BR'))
              && !(c.nodeType === 3 && !c.nodeValue.trim()) && !(c.nodeType === 1 && !c.innerText.trim()));
            if (!shown) { b.hidden = true; b.setAttribute('data-tabmap-hidden', ''); }
          }
          if (first) {
            let anchor = first;
            while (anchor.parentElement && anchor.parentElement.hidden) anchor = anchor.parentElement;
            anchor.parentNode.insertBefore(sentChip(kind, label), anchor);
          }
        }
      };
      setInterval(tidy, 700);
      setInterval(place, 400);
      addEventListener('resize', place);
      addEventListener('focusin', place);
      place();
      log('ready on ' + location.host + ', chat box ' + (composer() ? 'found' : 'not found'));
      } catch (e) { log('script failed: ' + e); }
    })();
    """
}

// MARK: Messages from the site's buttons

extension AIPanel: WKScriptMessageHandler {
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        if let text = body["log"] as? String { Self.log("page: " + text); return }
        guard let raw = body["add"] as? String, let scope = Scope(rawValue: raw) else { return }
        add(scope)
    }
}

/// WKUserContentController keeps its handlers alive; this keeps it from keeping the panel alive.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

// MARK: Navigation

extension AIPanel: WKNavigationDelegate, WKUIDelegate {
    /// Hosts that sign people in through a pop-up window, which must stay a pop-up for sign-in to finish.
    private static let signInHosts = ["accounts.google.com", "appleid.apple.com", "login.microsoftonline.com",
                                      "login.live.com", "auth.openai.com", "github.com", "x.com", "twitter.com"]

    private func isSignIn(_ url: URL?) -> Bool {
        guard let host = url?.host else { return true }  // about:blank pop-ups are filled in by script
        if let siteHost = site.host, host.hasSuffix(Self.domain(siteHost)) { return true }
        return Self.signInHosts.contains { host == $0 || host.hasSuffix("." + $0) } || host.contains("auth")
    }

    private static func domain(_ host: String) -> String {
        host.split(separator: ".").suffix(2).joined(separator: ".")
    }

    /// Links the chat opens in a new window go into the map, beside the current page.
    private func openInMap(_ url: URL) {
        let store = BrowserStore.shared
        if let active = store.map.activeTabID, store.openChild(of: active, url: url, activate: true) { return }
        store.openFromApp(url, app: nil)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url else { return .allow }
        if navigationAction.navigationType == .linkActivated, navigationAction.modifierFlags.contains(.command) {
            openInMap(url)
            return .cancel
        }
        let scheme = (url.scheme ?? "").lowercased()
        if !["http", "https", "about", "blob", "data", "javascript"].contains(scheme) {
            NSWorkspace.shared.open(url)
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let url = navigationAction.request.url
        if !isSignIn(url), let url {
            openInMap(url)
            return nil
        }
        // A small window of its own for sign-in, sharing the panel's session.
        let popup = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 640), configuration: configuration)
        popup.uiDelegate = self
        let window = NSWindow(contentRect: popup.frame, styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = url?.host ?? "Sign in"
        window.contentView = popup
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        popups.append(window)
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard let window = popups.first(where: { $0.contentView === webView }) else { return }
        window.close()
        popups.removeAll { $0 === window }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        let alert = NSAlert()
        alert.messageText = frame.request.url?.host ?? "This page says"
        alert.informativeText = message
        alert.runModal()
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        let alert = NSAlert()
        alert.messageText = frame.request.url?.host ?? "This page says"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        return panel.runModal() == .OK ? panel.urls : nil
    }
}

// MARK: Views

/// On top of everything in the window, the map included. Only the panel and the bubble take clicks.
struct AILayer: View {
    @ObservedObject private var panel = AIPanel.shared

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                Color.clear.allowsHitTesting(false)
                if panel.mode == .open && panel.morph == nil {
                    AIPanelView(size: geo.size)
                        .transition(.scale(scale: 0.92).combined(with: .opacity))
                }
                if panel.mode == .bubble && panel.morph == nil {
                    AIBubble(size: geo.size)
                        .transition(.scale(scale: 0.3).combined(with: .opacity))
                }
                if let morph = panel.morph {
                    AIMorphView(morph: morph, t: panel.morphT)
                }
            }
            .onAppear { panel.container = geo.size; panel.start() }
            .onChange(of: geo.size) { panel.container = $0 }
        }
    }
}

/// Every step between the panel and the bubble: the panel's picture shrinks and rounds into a
/// circle as it travels to the bubble's spot, and the bubble's sparkle fades in as it lands.
/// Run backwards, the bubble pops open into the panel.
private struct AIMorphView: View, Animatable {
    let morph: AIPanel.Morph
    var t: CGFloat

    var animatableData: CGFloat {
        get { t }
        set { t = newValue }
    }

    private static func mix(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }
    private static func ramp(_ t: CGFloat, _ from: CGFloat, _ to: CGFloat) -> CGFloat {
        let x = min(max((t - from) / (to - from), 0), 1)
        return x * x * (3 - 2 * x)
    }

    var body: some View {
        let p = morph.panel, d = AIPanel.bubbleSize
        // Size leads and position follows a little behind, so the panel first gathers itself and
        // then is drawn into the bubble, instead of sliding across the window at full size.
        let ts = min(max(t, -0.08), 1.08)
        let tp = Self.ramp(t, 0, 0.92) + (t > 1 ? t - 1 : 0)
        let w = max(Self.mix(p.width, d, min(1, sqrt(max(ts, 0)))) , d * 0.6)
        let h = max(Self.mix(p.height, d, min(1, sqrt(max(ts, 0)))), d * 0.6)
        let cx = Self.mix(p.midX, morph.bubble.x, tp)
        let cy = Self.mix(p.midY, morph.bubble.y, tp)
        let corner = min(Self.mix(12, d / 2, Self.ramp(t, 0.2, 0.9)), min(w, h) / 2)
        let scale = max(w / p.width, h / p.height)
        let icon = Self.ramp(t, 0.55, 0.95)
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)

        ZStack {
            content
                .frame(width: p.width, height: p.height)
                .scaleEffect(scale)
                .frame(width: w, height: h)
                .opacity(1 - Self.ramp(t, 0.45, 0.85))
            Image(systemName: "sparkles")
                .font(.system(size: 17, weight: .medium))
                .foregroundColor(.primary.opacity(0.8))
                .scaleEffect(0.6 + 0.4 * icon)
                .opacity(icon)
        }
        .frame(width: w, height: h)
        .background(.regularMaterial)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.22), radius: Self.mix(22, 8, min(max(t, 0), 1)), y: Self.mix(8, 3, min(max(t, 0), 1)))
        .position(x: cx, y: cy)
        .allowsHitTesting(false)
    }

    /// The panel as a picture: its header strip and the chat's last snapshot.
    private var content: some View {
        VStack(spacing: 0) {
            HStack {
                Text(morph.siteName)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.secondary)
                    .padding(.leading, 10)
                Spacer()
            }
            .frame(height: 28)
            if let image = morph.image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .clipped()
            } else {
                Color.clear
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct AIPanelView: View {
    @ObservedObject private var panel = AIPanel.shared
    let size: CGSize
    @State private var dragStart: CGRect?

    private static let header: CGFloat = 28
    private static let corner: CGFloat = 12

    var body: some View {
        let f = panel.placedFrame(in: size)
        VStack(spacing: 0) {
            header(f)
            AIWebHost(webView: panel.webView, corner: Self.corner)
        }
        .frame(width: f.width, height: f.height)
        .background(
            RoundedRectangle(cornerRadius: Self.corner, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Self.corner, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                .allowsHitTesting(false)
        )
        .overlay(alignment: .bottom) {
            if let note = panel.note {
                Text(note)
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 14)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomTrailing) { resizeHandle(f) }
        .shadow(color: .black.opacity(0.22), radius: 22, y: 8)
        .offset(x: f.minX, y: f.minY)
    }

    private func header(_ f: CGRect) -> some View {
        HStack(spacing: 2) {
            Menu {
                ForEach(AISite.presets) { site in
                    Button(site.name) { panel.choose(site: site.url) }
                }
                Divider()
                Button("Other Site…") { panel.chooseCustomSite() }
                Divider()
                Button("Reload") { panel.webView.reload() }
                Button("Back") { panel.webView.goBack() }.disabled(!panel.webView.canGoBack)
            } label: {
                HStack(spacing: 3) {
                    Text(AISite.named(for: panel.site)).font(.system(size: 11.5, weight: .semibold))
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                }
                .foregroundColor(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .padding(.leading, 10)

            Spacer(minLength: 8)

            headerButton(panel.pinned ? "pin.fill" : "pin",
                         panel.pinned ? "Unpin: each row gets its own chat again" : "Pin: keep this chat as you move between rows") {
                panel.togglePin()
            }
            headerButton("square.and.pencil", "New chat") { panel.newChat() }
            Divider().frame(height: 12).padding(.horizontal, 3)
            headerButton("doc.badge.plus", "Add this page to the chat") { panel.add(.page) }
            headerButton("rectangle.split.3x1", "Add every page in this row to the chat") { panel.add(.lane) }
            headerButton("minus", "Shrink to a bubble") { panel.set(.bubble) }
            headerButton("xmark", "Close") { panel.set(.closed) }
                .padding(.trailing, 6)
        }
        .frame(height: Self.header)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { value in
                    let start = dragStart ?? f
                    dragStart = start
                    panel.frame = start.offsetBy(dx: value.translation.width, dy: value.translation.height)
                }
                .onEnded { value in
                    dragStart = nil
                    // The gesture's predicted end tells how hard it was thrown.
                    let throwBy = CGSize(width: value.predictedEndTranslation.width - value.translation.width,
                                         height: value.predictedEndTranslation.height - value.translation.height)
                    if panel.fling(velocity: CGSize(width: throwBy.width * 4, height: throwBy.height * 4)) { return }
                    panel.frame = panel.placedFrame(in: size)
                    panel.saveFrames()
                }
        )
    }

    private func headerButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.secondary)
                .frame(width: 22, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func resizeHandle(_ f: CGRect) -> some View {
        Color.clear
            .frame(width: 16, height: 16)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.crosshair.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = dragStart ?? f
                        dragStart = start
                        panel.frame = CGRect(x: start.minX, y: start.minY,
                                             width: max(AIPanel.minSize.width, start.width + value.translation.width),
                                             height: max(AIPanel.minSize.height, start.height + value.translation.height))
                    }
                    .onEnded { _ in
                        dragStart = nil
                        panel.saveFrames()
                    }
            )
    }
}

/// The panel shrunk to a circle. Drag it anywhere; click it to open the panel again.
private struct AIBubble: View {
    @ObservedObject private var panel = AIPanel.shared
    let size: CGSize
    @State private var dragStart: CGPoint?
    @State private var hover = false

    var body: some View {
        let c = panel.placedBubble(in: size)
        let key = Shortcuts.shared.combo(.aiPanel)?.display ?? ""
        let d = AIPanel.bubbleSize
        Image(systemName: "sparkles")
            .font(.system(size: 17, weight: .medium))
            .foregroundColor(.primary.opacity(0.8))
            .frame(width: d, height: d)
            .background(.regularMaterial, in: Circle())
            .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
            .shadow(color: .black.opacity(hover ? 0.3 : 0.2), radius: hover ? 12 : 8, y: 3)
            .scaleEffect(hover && dragStart == nil ? 1.06 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.8), value: hover)
            .contentShape(Circle())
            .onHover { hover = $0 }
            .help(key.isEmpty ? AISite.named(for: panel.site) : "\(AISite.named(for: panel.site)) (\(key))")
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { value in
                        let start = dragStart ?? c
                        dragStart = start
                        if hypot(value.translation.width, value.translation.height) > 3 {
                            panel.bubbleCenter = CGPoint(x: start.x + value.translation.width,
                                                         y: start.y + value.translation.height)
                        }
                    }
                    .onEnded { value in
                        dragStart = nil
                        if hypot(value.translation.width, value.translation.height) <= 3 {
                            panel.set(.open)
                        } else {
                            panel.bubbleCenter = panel.placedBubble(in: size)
                            panel.saveFrames()
                        }
                    }
            )
            .position(c)
    }
}

/// Holds the panel's long-lived web view; rounds its lower corners to match the panel.
private struct AIWebHost: NSViewRepresentable {
    let webView: WKWebView
    let corner: CGFloat

    func makeNSView(context: Context) -> NSView {
        let host = NSView()
        host.wantsLayer = true
        host.layer?.cornerRadius = corner
        host.layer?.cornerCurve = .continuous
        host.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]  // bottom in AppKit's flipped-up layer
        host.layer?.masksToBounds = true
        attach(to: host)
        return host
    }

    func updateNSView(_ host: NSView, context: Context) {
        if webView.superview !== host { attach(to: host) }
    }

    private func attach(to host: NSView) {
        // The lane's chat replaces the one shown before; that one stays alive, off screen.
        host.subviews.filter { $0 !== webView }.forEach { $0.removeFromSuperview() }
        webView.removeFromSuperview()
        webView.frame = host.bounds
        webView.autoresizingMask = [.width, .height]
        host.addSubview(webView)
    }
}
