import AppKit
import Combine
import WebKit
import TabMapCore

/// The WebKit side of extensions (macOS 15.4 and later): one `WKWebExtensionController` shared by every
/// page, one loaded context per enabled extension, and adapters that show Tabmap's window and loaded
/// tabs to extensions the way `browser.tabs` and `browser.windows` expect.
@available(macOS 15.4, *)
@MainActor
final class ExtensionRuntime: NSObject, WKWebExtensionControllerDelegate {
    let controller: WKWebExtensionController
    private(set) var contexts: [String: WKWebExtensionContext] = [:]
    private var tabs: [TabID: ExtensionTab] = [:]
    private(set) lazy var window = ExtensionWindow(runtime: self)
    private var subscriptions: Set<AnyCancellable> = []
    private var loadingWatch: [TabID: AnyCancellable] = [:]
    private var lastActive: TabID?
    private var lastMeta: [TabID: String] = [:]
    private var keyMonitor: Any?
    private var attached = false
    /// The view the next action popup should hang from (the button that was clicked).
    var pendingAnchor: NSView?
    private unowned let manager: ExtensionManager

    init(manager: ExtensionManager) {
        self.manager = manager
        let profile = ProfileContext.current.profile
        let configuration: WKWebExtensionController.Configuration =
            profile.isDefault ? .default() : .init(identifier: profile.id)
        configuration.defaultWebsiteDataStore = ProfileSwitcher.shared.websiteDataStore
        controller = WKWebExtensionController(configuration: configuration)
        super.init()
        controller.delegate = self
        // The first pages are made while BrowserStore.shared is still being created; wait for it.
        DispatchQueue.main.async { [weak self] in self?.attachToStore() }
    }

    // MARK: Loading extensions

    struct Preview {
        let name: String
        let version: String
        let permissions: [String]
        let sites: [String]
        let limitations: [String]
        let errors: [String]
    }

    static func makeExtension(kind: InstalledExtension.Kind, path: String) async throws -> WKWebExtension {
        let url = URL(fileURLWithPath: path)
        if kind == .safari {
            guard let bundle = Bundle(url: url) else {
                throw NSError(domain: "Tabmap", code: 1, userInfo: [NSLocalizedDescriptionKey: "The Safari extension at \(path) could not be opened."])
            }
            return try await WKWebExtension(appExtensionBundle: bundle)
        }
        return try await WKWebExtension(resourceBaseURL: url)
    }

    /// Reads an extension without loading it, for the "Add …?" question.
    static func preview(kind: InstalledExtension.Kind, path: String) async throws -> Preview {
        let ext = try await makeExtension(kind: kind, path: path)
        var sites = ext.allRequestedMatchPatterns.map(\.string).sorted()
        if sites.contains(where: { $0 == "<all_urls>" || $0.hasPrefix("*://*/") || $0 == "*://*/*" }) {
            sites = ["all websites"]
        }
        return Preview(
            name: ext.displayName ?? URL(fileURLWithPath: path).lastPathComponent,
            version: ext.displayVersion ?? ext.version ?? "",
            permissions: ext.requestedPermissions.map(\.rawValue).sorted(),
            sites: sites,
            limitations: ManifestCheck.limitations(of: ext.manifest),
            errors: ext.errors.map(\.localizedDescription))
    }

    /// Loads (or reloads) one installed extension. Returns problems worth showing in Settings.
    @discardableResult
    func load(_ record: InstalledExtension) async -> (name: String?, version: String?, problems: [String]) {
        unload(record.id)
        guard record.enabled else { return (nil, nil, []) }
        do {
            let ext = try await Self.makeExtension(kind: record.kind, path: record.path)
            let context = WKWebExtensionContext(for: ext)
            context.uniqueIdentifier = record.id
            // A stable address, so the extension's own pages and storage survive relaunches.
            if let base = URL(string: "webkit-extension://\(record.id.lowercased())/") { context.baseURL = base }
            context.isInspectable = true
            context.inspectionName = ext.displayName
            // The user agreed to what it asked for when adding it.
            for permission in ext.requestedPermissions {
                context.setPermissionStatus(.grantedExplicitly, for: permission)
            }
            for pattern in ext.allRequestedMatchPatterns {
                context.setPermissionStatus(.grantedExplicitly, for: pattern)
            }
            try controller.load(context)
            contexts[record.id] = context
            var problems = ManifestCheck.limitations(of: ext.manifest)
            problems += (ext.errors + context.errors).map(\.localizedDescription)
            manager.actionsChanged()
            return (ext.displayName, ext.displayVersion ?? ext.version, problems)
        } catch {
            return (nil, nil, ["Couldn't load: \(error.localizedDescription)"])
        }
    }

    func unload(_ id: String) {
        guard let context = contexts.removeValue(forKey: id) else { return }
        try? controller.unload(context)
        manager.actionsChanged()
    }

    func context(_ id: String) -> WKWebExtensionContext? { contexts[id] }

    func id(of context: WKWebExtensionContext) -> String? {
        contexts.first { $0.value === context }?.key
    }

    // MARK: Actions (toolbar buttons)

    var activeTab: ExtensionTab? {
        guard let id = BrowserStore.shared.map.activeTabID else { return nil }
        return tabs[id]
    }

    func action(for id: String) -> WKWebExtension.Action? {
        contexts[id]?.action(for: activeTab)
    }

    func performAction(_ id: String, anchor: NSView?) {
        guard let context = contexts[id] else { return }
        pendingAnchor = anchor
        context.performAction(for: activeTab)
    }

    func optionsURL(_ id: String) -> URL? { contexts[id]?.optionsPageURL }

    func openOptions(_ id: String) {
        guard let context = contexts[id], let url = context.optionsPageURL,
              let configuration = context.webViewConfiguration else { return }
        ExtensionPageWindow.show(url: url, configuration: configuration,
                                 title: "\(context.webExtension.displayName ?? "Extension") Options")
    }

    /// Extension items for a page's right-click menu.
    func menuItems(for webView: WKWebView) -> [NSMenuItem] {
        guard let tab = tabs.values.first(where: { $0.page?.webView === webView }) else { return [] }
        return contexts.values.flatMap { $0.menuItems(for: tab) }
    }

    // MARK: Following the browser's tabs

    private func attachToStore() {
        guard !attached else { return }
        attached = true
        let store = BrowserStore.shared
        store.$loadedIDs
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.syncTabs() }
            .store(in: &subscriptions)
        store.$map
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.syncActiveAndMeta() }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in guard let self else { return }; self.controller.didFocusWindow(self.window) }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .sink { [weak self] _ in self?.controller.didFocusWindow(nil) }
            .store(in: &subscriptions)
        controller.didOpenWindow(window)
        controller.didFocusWindow(window)
        syncTabs()
        syncActiveAndMeta()

        // Keyboard shortcuts extensions declare under "commands".
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.modifierFlags.intersection([.command, .control, .option]).isEmpty == false else { return event }
            for context in self.contexts.values where context.performCommand(for: event) { return nil }
            return event
        }
    }

    /// Opens and closes tab adapters to match the pages in memory.
    func syncTabs() {
        let store = BrowserStore.shared
        let loaded = store.loadedIDs
        for id in loaded {
            guard let page = store.page(for: id) else { continue }
            if let existing = tabs[id] {
                if existing.page !== page {
                    // The same tab got a new web view (back from the app dock, for instance).
                    let fresh = ExtensionTab(id: id, page: page, runtime: self)
                    tabs[id] = fresh
                    watchLoading(fresh)
                    controller.didReplaceTab(existing, with: fresh)
                }
                continue
            }
            let tab = ExtensionTab(id: id, page: page, runtime: self)
            tabs[id] = tab
            watchLoading(tab)
            controller.didOpenTab(tab)
        }
        for (id, tab) in tabs where !loaded.contains(id) {
            tabs[id] = nil
            loadingWatch[id] = nil
            lastMeta[id] = nil
            controller.didCloseTab(tab)
            if lastActive == id { lastActive = nil }
        }
        syncActiveAndMeta()
    }

    private func watchLoading(_ tab: ExtensionTab) {
        guard let page = tab.page else { return }
        loadingWatch[tab.id] = page.$isLoading
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self, weak tab] _ in
                guard let self, let tab else { return }
                self.controller.didChangeTabProperties(.loading, for: tab)
            }
    }

    private func syncActiveAndMeta() {
        let map = BrowserStore.shared.map
        let active = map.activeTabID
        if active != lastActive, let id = active, let tab = tabs[id] {
            controller.didActivateTab(tab, previousActiveTab: lastActive.flatMap { tabs[$0] })
            lastActive = id
            manager.actionsChanged()
        }
        for (id, tab) in tabs {
            let current = map.tab(id)
            let meta = (current?.url?.absoluteString ?? "") + "\u{1}" + (current?.title ?? "") + "\u{1}" + ((current?.pinned ?? false) ? "p" : "")
            guard lastMeta[id] != meta else { continue }
            let first = lastMeta[id] == nil
            lastMeta[id] = meta
            if !first { controller.didChangeTabProperties([.URL, .title, .pinned], for: tab) }
        }
    }

    func orderedTabs() -> [ExtensionTab] {
        BrowserStore.shared.map.trails.flatMap(\.tabs).compactMap { tabs[$0.id] }
    }

    func tab(for id: TabID) -> ExtensionTab? { tabs[id] }

    // MARK: WKWebExtensionControllerDelegate

    func webExtensionController(_ controller: WKWebExtensionController,
                                openWindowsFor extensionContext: WKWebExtensionContext) -> [any WKWebExtensionWindow] {
        BrowserStore.shared.window == nil ? [] : [window]
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                focusedWindowFor extensionContext: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        NSApp.isActive && BrowserStore.shared.window != nil ? window : nil
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                openNewTabUsing configuration: WKWebExtension.TabConfiguration,
                                for extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping ((any WKWebExtensionTab)?, (any Error)?) -> Void) {
        let store = BrowserStore.shared
        let before = store.loadedIDs
        if let url = configuration.url, isExtensionPage(url, of: extensionContext) {
            openExtensionPage(url, context: extensionContext)
        } else if let url = configuration.url {
            if let parent = store.map.activeTabID, store.map.activeTab?.isBlank == false {
                store.openChild(of: parent, url: url, activate: configuration.shouldBeActive)
            } else {
                store.open(url, allowDuplicate: true)
            }
        } else {
            store.newTabInTrail()
        }
        syncTabs()
        let opened = store.loadedIDs.subtracting(before).first ?? store.map.activeTabID
        completionHandler(opened.flatMap { tabs[$0] }, nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                openNewWindowUsing configuration: WKWebExtension.WindowConfiguration,
                                for extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping ((any WKWebExtensionWindow)?, (any Error)?) -> Void) {
        // Tabmap has one window; a "new window" becomes a new row in the map.
        let urls = configuration.tabURLs
        if urls.isEmpty {
            BrowserStore.shared.newTrail()
        } else {
            BrowserStore.shared.openTrail(urls)
        }
        syncTabs()
        completionHandler(window, nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                openOptionsPageFor extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping ((any Error)?) -> Void) {
        if let id = id(of: extensionContext) { openOptions(id) }
        completionHandler(nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                promptForPermissions permissions: Set<WKWebExtension.Permission>,
                                in tab: (any WKWebExtensionTab)?,
                                for extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping (Set<WKWebExtension.Permission>, Date?) -> Void) {
        let names = permissions.map(\.rawValue).sorted()
        let allowed = ask(extensionContext, wants: "use: " + names.joined(separator: ", "))
        completionHandler(allowed ? permissions : [], nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                promptForPermissionToAccess urls: Set<URL>,
                                in tab: (any WKWebExtensionTab)?,
                                for extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping (Set<URL>, Date?) -> Void) {
        let hosts = Set(urls.compactMap(\.host)).sorted()
        let allowed = ask(extensionContext, wants: "read and change pages on " + hosts.joined(separator: ", "))
        completionHandler(allowed ? urls : [], nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController,
                                promptForPermissionMatchPatterns matchPatterns: Set<WKWebExtension.MatchPattern>,
                                in tab: (any WKWebExtensionTab)?,
                                for extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping (Set<WKWebExtension.MatchPattern>, Date?) -> Void) {
        let sites = matchPatterns.map(\.string).sorted()
        let allowed = ask(extensionContext, wants: "read and change pages on " + sites.joined(separator: ", "))
        completionHandler(allowed ? matchPatterns : [], nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController, didUpdate action: WKWebExtension.Action,
                                forExtensionContext context: WKWebExtensionContext) {
        manager.actionsChanged()
    }

    func webExtensionController(_ controller: WKWebExtensionController, presentActionPopup action: WKWebExtension.Action,
                                for context: WKWebExtensionContext,
                                completionHandler: @escaping ((any Error)?) -> Void) {
        guard let popover = action.popupPopover else {
            completionHandler(NSError(domain: "Tabmap", code: 2, userInfo: [NSLocalizedDescriptionKey: "No popup"]))
            return
        }
        let id = id(of: context)
        let anchor = pendingAnchor?.window != nil ? pendingAnchor : id.flatMap { manager.anchor(for: $0) } ?? manager.anchor(for: ExtensionManager.menuAnchorKey)
        pendingAnchor = nil
        popover.behavior = .transient
        if let anchor, anchor.window != nil {
            popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: anchor.isFlipped ? .maxY : .minY)
        } else if let content = BrowserStore.shared.window?.contentView {
            // No button to hang it from (the island is hidden): drop it from the top right of the page.
            let spot = NSRect(x: content.bounds.maxX - 60, y: content.isFlipped ? 8 : content.bounds.maxY - 8, width: 1, height: 1)
            popover.show(relativeTo: spot, of: content, preferredEdge: content.isFlipped ? .maxY : .minY)
        }
        completionHandler(nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController, sendMessage message: Any,
                                toApplicationWithIdentifier applicationIdentifier: String?,
                                for extensionContext: WKWebExtensionContext,
                                replyHandler: @escaping (Any?, (any Error)?) -> Void) {
        replyHandler(nil, NSError(domain: "Tabmap", code: 3, userInfo: [
            NSLocalizedDescriptionKey: "Tabmap can't pass messages to apps on this Mac (native messaging)."]))
    }

    func webExtensionController(_ controller: WKWebExtensionController, connectUsing port: WKWebExtension.MessagePort,
                                for extensionContext: WKWebExtensionContext,
                                completionHandler: @escaping ((any Error)?) -> Void) {
        completionHandler(NSError(domain: "Tabmap", code: 3, userInfo: [
            NSLocalizedDescriptionKey: "Tabmap can't connect extensions to apps on this Mac (native messaging)."]))
    }

    // MARK: Helpers

    private func isExtensionPage(_ url: URL, of context: WKWebExtensionContext) -> Bool {
        url.scheme == context.baseURL.scheme && url.host == context.baseURL.host
    }

    /// An extension's own page (its dashboard, a welcome page) needs the extension's web view setup,
    /// so it opens as a fresh tab built from that configuration.
    private func openExtensionPage(_ url: URL, context: WKWebExtensionContext) {
        guard let configuration = context.webViewConfiguration else { return }
        let store = BrowserStore.shared
        if store.map.activeTabID == nil { store.newTrail() }
        if let parent = store.map.activeTabID,
           let webView = store.adoptPopup(from: parent, configuration: configuration, url: url) {
            webView.load(URLRequest(url: url))
        } else {
            ExtensionPageWindow.show(url: url, configuration: configuration,
                                     title: context.webExtension.displayName ?? "Extension")
        }
    }

    private func ask(_ context: WKWebExtensionContext, wants what: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Allow “\(context.webExtension.displayName ?? "this extension")” to \(what)?"
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Don't Allow")
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// One loaded page, as extensions see it.
@available(macOS 15.4, *)
@MainActor
final class ExtensionTab: NSObject, WKWebExtensionTab {
    let id: TabID
    weak var page: WebTab?
    private unowned let runtime: ExtensionRuntime

    init(id: TabID, page: WebTab, runtime: ExtensionRuntime) {
        self.id = id
        self.page = page
        self.runtime = runtime
    }

    private var store: BrowserStore { .shared }

    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? { runtime.window }

    func indexInWindow(for context: WKWebExtensionContext) -> Int {
        runtime.orderedTabs().firstIndex { $0 === self } ?? NSNotFound
    }

    func parentTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        store.map.tab(id)?.openerID.flatMap { runtime.tab(for: $0) }
    }

    func webView(for context: WKWebExtensionContext) -> WKWebView? { page?.webView }

    func title(for context: WKWebExtensionContext) -> String? {
        page?.webView.title ?? store.map.tab(id)?.title
    }

    func isPinned(for context: WKWebExtensionContext) -> Bool { store.map.tab(id)?.pinned ?? false }

    func isSelected(for context: WKWebExtensionContext) -> Bool { store.map.activeTabID == id }

    func url(for context: WKWebExtensionContext) -> URL? { page?.webView.url ?? store.map.tab(id)?.url }

    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool { !(page?.webView.isLoading ?? false) }

    func size(for context: WKWebExtensionContext) -> CGSize { page?.webView.bounds.size ?? .zero }

    func zoomFactor(for context: WKWebExtensionContext) -> Double { Double(page?.webView.pageZoom ?? 1) }

    func setZoomFactor(_ zoomFactor: Double, for context: WKWebExtensionContext,
                       completionHandler: @escaping ((any Error)?) -> Void) {
        page?.webView.pageZoom = CGFloat(zoomFactor)
        completionHandler(nil)
    }

    func loadURL(_ url: URL, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        page?.load(url)
        completionHandler(nil)
    }

    func reload(fromOrigin: Bool, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if fromOrigin { page?.webView.reloadFromOrigin() } else { page?.webView.reload() }
        completionHandler(nil)
    }

    func goBack(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        page?.webView.goBack()
        completionHandler(nil)
    }

    func goForward(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        page?.webView.goForward()
        completionHandler(nil)
    }

    func activate(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        store.choose(id)
        completionHandler(nil)
    }

    func close(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        store.closeTab(id)
        completionHandler(nil)
    }

    func takeSnapshot(using configuration: WKSnapshotConfiguration, for context: WKWebExtensionContext,
                      completionHandler: @escaping (NSImage?, (any Error)?) -> Void) {
        guard let webView = page?.webView else { completionHandler(nil, nil); return }
        webView.takeSnapshot(with: configuration) { image, error in completionHandler(image, error) }
    }

    /// A click on the extension's button counts as the user granting it this tab ("activeTab").
    func shouldGrantPermissionsOnUserGesture(for context: WKWebExtensionContext) -> Bool { true }
}

/// Tabmap's one window, as extensions see it.
@available(macOS 15.4, *)
@MainActor
final class ExtensionWindow: NSObject, WKWebExtensionWindow {
    private unowned let runtime: ExtensionRuntime

    init(runtime: ExtensionRuntime) { self.runtime = runtime }

    private var nsWindow: NSWindow? { BrowserStore.shared.window }

    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] { runtime.orderedTabs() }

    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? { runtime.activeTab }

    func windowType(for context: WKWebExtensionContext) -> WKWebExtension.WindowType { .normal }

    func windowState(for context: WKWebExtensionContext) -> WKWebExtension.WindowState {
        guard let nsWindow else { return .normal }
        if nsWindow.isMiniaturized { return .minimized }
        if nsWindow.styleMask.contains(.fullScreen) { return .fullscreen }
        if nsWindow.isZoomed { return .maximized }
        return .normal
    }

    func isPrivate(for context: WKWebExtensionContext) -> Bool { false }

    func frame(for context: WKWebExtensionContext) -> CGRect { nsWindow?.frame ?? .null }

    func screenFrame(for context: WKWebExtensionContext) -> CGRect { nsWindow?.screen?.frame ?? NSScreen.main?.frame ?? .null }

    func focus(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        nsWindow?.makeKeyAndOrderFront(nil)
        completionHandler(nil)
    }
}

/// A small window for an extension's options page (and its pages when there is no tab to put them in).
@MainActor
final class ExtensionPageWindow: NSObject, NSWindowDelegate {
    private static var open: [ExtensionPageWindow] = []
    private let window: NSWindow

    private init(url: URL, configuration: WKWebViewConfiguration, title: String) {
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 720, height: 560), configuration: configuration)
        if #available(macOS 13.3, *) { webView.isInspectable = true }
        window = NSWindow(contentRect: webView.frame, styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = title
        window.contentView = webView
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        webView.load(URLRequest(url: url))
    }

    static func show(url: URL, configuration: WKWebViewConfiguration, title: String) {
        if let existing = open.first(where: { ($0.window.contentView as? WKWebView)?.url?.host == url.host && $0.window.title == title }) {
            (existing.window.contentView as? WKWebView)?.load(URLRequest(url: url))
            existing.window.makeKeyAndOrderFront(nil)
            return
        }
        let page = ExtensionPageWindow(url: url, configuration: configuration, title: title)
        open.append(page)
        page.window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        Self.open.removeAll { $0 === self }
    }
}
