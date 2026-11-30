import AppKit
import SwiftUI
import WebKit
import TabMapCore

/// Browser extensions: what is installed (per profile), adding and removing them, and the bits of UI
/// state the island and Settings show. The WebKit work lives in `ExtensionRuntime`, which needs
/// macOS 15.4; on older systems this keeps the list but loads nothing.
@MainActor
final class ExtensionManager: ObservableObject {
    static let shared = ExtensionManager()
    static let menuAnchorKey = "tabmap.extensions.menu"

    static var isSupported: Bool {
        if #available(macOS 15.4, *) { return true }
        return false
    }

    /// One installed extension's button, as the island draws it.
    struct ActionInfo: Identifiable {
        let id: String
        let name: String
        let icon: NSImage?
        let badge: String
        let enabled: Bool
    }

    /// A Safari web extension found inside an app on this Mac.
    struct SafariCandidate: Identifiable, Equatable {
        var id: String { path }
        let path: String
        let bundleID: String
        let appName: String
    }

    @Published private(set) var installed: [InstalledExtension] = []
    /// Load errors and features that won't work, by extension id.
    @Published private(set) var problems: [String: [String]] = [:]
    @Published private(set) var safariCandidates: [SafariCandidate] = []
    /// What is happening right now ("Downloading uBlock Origin Lite…"), for Settings.
    @Published private(set) var status: String?
    /// Bumped when any extension's button changes (icon, badge, the tab in front).
    @Published private(set) var actionsVersion = 0

    private let root: URL
    private var listURL: URL { root.appendingPathComponent("extensions.json") }
    private var runtimeBox: AnyObject?
    private var anchors: [String: WeakView] = [:]
    private var started = false

    private struct WeakView { weak var view: NSView? }

    @available(macOS 15.4, *)
    private var runtime: ExtensionRuntime? { runtimeBox as? ExtensionRuntime }

    private init() {
        root = ProfileContext.current.dataDirectory.appendingPathComponent("Extensions", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: listURL),
           let list = try? decoder.decode([InstalledExtension].self, from: data) {
            installed = list
        }
        // Start straight away, so background scripts run before the first page opens.
        if #available(macOS 15.4, *), installed.contains(where: \.enabled) {
            DispatchQueue.main.async { [weak self] in self?.startIfNeeded() }
        }
    }

    // MARK: Hooking into pages

    /// Every page's configuration goes through here, so extensions reach every tab.
    func install(in configuration: WKWebViewConfiguration) {
        guard #available(macOS 15.4, *) else { return }
        startIfNeeded()
        configuration.webExtensionController = runtime?.controller
        ExtensionStorePages.shared.install(in: configuration)
    }

    func isInstalled(_ link: ExtensionStoreLink) -> Bool {
        installed.contains { $0.store == link.store && $0.storeID == link.id }
    }

    @available(macOS 15.4, *)
    private func startIfNeeded() {
        guard !started else { return }
        started = true
        let runtime = ExtensionRuntime(manager: self)
        runtimeBox = runtime
        Task { @MainActor in
            for record in installed where record.enabled { await loadRecord(record) }
        }
    }

    @available(macOS 15.4, *)
    private func loadRecord(_ record: InstalledExtension) async {
        guard let runtime else { return }
        let result = await runtime.load(record)
        problems[record.id] = result.problems.isEmpty ? nil : result.problems
        // Keep the shown name and version in step with what is on disk (an unpacked folder may change).
        if let index = installed.firstIndex(where: { $0.id == record.id }) {
            var changed = installed[index]
            if let name = result.name, !name.isEmpty { changed.name = name }
            if let version = result.version, !version.isEmpty { changed.version = version }
            if changed != installed[index] { installed[index] = changed; save() }
        }
    }

    /// Adds extension items to a page's right-click menu.
    func addMenuItems(to menu: NSMenu, for webView: WKWebView) {
        guard #available(macOS 15.4, *), let runtime else { return }
        let items = runtime.menuItems(for: webView)
        guard !items.isEmpty else { return }
        menu.addItem(.separator())
        items.forEach { menu.addItem($0) }
    }

    // MARK: Buttons

    func actionsChanged() { actionsVersion &+= 1 }

    func registerAnchor(_ view: NSView, for key: String) { anchors[key] = WeakView(view: view) }

    func anchor(for key: String) -> NSView? {
        guard let view = anchors[key]?.view, view.window != nil else { return nil }
        return view
    }

    var hasEnabledExtensions: Bool { installed.contains { $0.enabled } }

    func actionInfo(for record: InstalledExtension) -> ActionInfo {
        var icon: NSImage?
        var badge = ""
        var enabled = record.enabled
        var name = record.name
        if #available(macOS 15.4, *), let action = runtime?.action(for: record.id) {
            icon = action.icon(for: CGSize(width: 16, height: 16))
            badge = action.badgeText
            enabled = enabled && action.isEnabled
            if !action.label.isEmpty { name = action.label }
        }
        return ActionInfo(id: record.id, name: name, icon: icon, badge: badge, enabled: enabled)
    }

    var pinnedActions: [ActionInfo] {
        installed.filter { $0.enabled && $0.pinned }.map(actionInfo(for:))
    }

    /// Clicking an extension's button: its popup, or whatever it does on a click.
    func performAction(_ id: String, anchor key: String? = nil) {
        guard #available(macOS 15.4, *), let runtime else { return }
        runtime.performAction(id, anchor: anchor(for: key ?? id) ?? anchor(for: Self.menuAnchorKey))
        if let action = runtime.action(for: id), action.hasUnreadBadgeText { action.hasUnreadBadgeText = false }
    }

    func hasOptions(_ id: String) -> Bool {
        guard #available(macOS 15.4, *), let runtime else { return false }
        return runtime.optionsURL(id) != nil
    }

    func openOptions(_ id: String) {
        guard #available(macOS 15.4, *), let runtime else { return }
        runtime.openOptions(id)
    }

    /// The store link for the page in front, if it is an extension's page in a store.
    var frontStoreLink: ExtensionStoreLink? {
        guard let url = BrowserStore.shared.frontURL else { return nil }
        return ExtensionStoreLink.parse(url.absoluteString)
    }

    /// The puzzle-piece menu in the island.
    func showMenu() {
        guard let anchor = anchor(for: Self.menuAnchorKey) else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let enabled = installed.filter(\.enabled)
        if enabled.isEmpty {
            let none = NSMenuItem(title: Self.isSupported ? "No extensions turned on" : "Extensions need macOS 15.4 or later",
                                  action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        for record in enabled {
            let info = actionInfo(for: record)
            let title = info.badge.isEmpty ? info.name : "\(info.name)  (\(info.badge))"
            let item = ClosureMenuItem(title: title) { [weak self] in
                self?.performAction(record.id, anchor: Self.menuAnchorKey)
            }
            item.image = Self.menuIcon(info.icon)
            item.isEnabled = info.enabled
            menu.addItem(item)
        }
        if !enabled.isEmpty {
            menu.addItem(.separator())
            let pinMenu = NSMenu()
            for record in enabled {
                let item = ClosureMenuItem(title: record.name) { [weak self] in self?.setPinned(record.id, !record.pinned) }
                item.state = record.pinned ? .on : .off
                pinMenu.addItem(item)
            }
            let pin = NSMenuItem(title: "Show in Address Bar", action: nil, keyEquivalent: "")
            pin.submenu = pinMenu
            menu.addItem(pin)
            let optionsMenu = NSMenu()
            for record in enabled where hasOptions(record.id) {
                optionsMenu.addItem(ClosureMenuItem(title: record.name) { [weak self] in self?.openOptions(record.id) })
            }
            if !optionsMenu.items.isEmpty {
                let options = NSMenuItem(title: "Extension Options", action: nil, keyEquivalent: "")
                options.submenu = optionsMenu
                menu.addItem(options)
            }
        }
        if let link = frontStoreLink, Self.isSupported {
            menu.addItem(.separator())
            let title = BrowserStore.shared.map.activeTab?.displayTitle ?? "This Extension"
            let short = title.count > 40 ? String(title.prefix(40)) + "…" : title
            menu.addItem(ClosureMenuItem(title: "Add “\(short)” to Tabmap") { [weak self] in
                Task { await self?.addFromStore(link) }
            })
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: "Manage Extensions…") { Self.openSettings() })
        let point = NSPoint(x: 0, y: anchor.isFlipped ? anchor.bounds.maxY + 6 : -6)
        menu.popUp(positioning: nil, at: point, in: anchor)
    }

    private static func menuIcon(_ image: NSImage?) -> NSImage? {
        guard let image else { return NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: nil) }
        let copy = image.copy() as? NSImage ?? image
        copy.size = NSSize(width: 16, height: 16)
        return copy
    }

    static func openSettings() {
        NSApp.activate(ignoringOtherApps: true)
        if #available(macOS 14.0, *) {
            NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        } else {
            NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
        }
    }

    // MARK: Changing the list

    func setEnabled(_ id: String, _ enabled: Bool) {
        guard let index = installed.firstIndex(where: { $0.id == id }) else { return }
        installed[index].enabled = enabled
        save()
        guard #available(macOS 15.4, *) else { return }
        startIfNeeded()
        if enabled {
            let record = installed[index]
            Task { await loadRecord(record) }
        } else {
            runtime?.unload(id)
            problems[id] = nil
        }
    }

    func setPinned(_ id: String, _ pinned: Bool) {
        guard let index = installed.firstIndex(where: { $0.id == id }) else { return }
        installed[index].pinned = pinned
        save()
        actionsChanged()
    }

    /// Reloads an extension from disk (picks up edits to an unpacked folder).
    func reload(_ id: String) {
        guard #available(macOS 15.4, *), let record = installed.first(where: { $0.id == id }) else { return }
        startIfNeeded()
        Task { await loadRecord(record) }
    }

    func remove(_ id: String) {
        guard let record = installed.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = "Remove “\(record.name)”?"
        alert.informativeText = "Its settings and saved data are removed too."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if #available(macOS 15.4, *), let runtime {
            if let context = runtime.context(id) {
                // Clear its storage before letting it go.
                let controller = runtime.controller
                controller.fetchDataRecord(ofTypes: WKWebExtensionController.allExtensionDataTypes, for: context) { data in
                    if let data {
                        controller.removeData(ofTypes: WKWebExtensionController.allExtensionDataTypes, from: [data]) {}
                    }
                }
            }
            runtime.unload(id)
        }
        installed.removeAll { $0.id == id }
        problems[id] = nil
        if record.kind == .package { try? FileManager.default.removeItem(atPath: packageFolder(id).path) }
        save()
        refreshSafariCandidates()
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(installed) { try? data.write(to: listURL, options: .atomic) }
    }

    // MARK: Adding

    /// "Load unpacked": an extension folder used where it is.
    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose an extension folder (the one with manifest.json in it)."
        panel.prompt = "Add Extension"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let folder = ExtensionPackage.manifestRoot(in: url) else {
            fail("That folder has no manifest.json, so it isn't an unpacked extension.")
            return
        }
        Task { await add(kind: .folder, path: folder.path, origin: url.path) }
    }

    /// A .crx (Chrome, Edge), .xpi (Firefox) or .zip file.
    func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose a Chrome .crx, Firefox .xpi or a zipped extension."
        panel.prompt = "Add Extension"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                let data = try Data(contentsOf: url)
                await addPackage(data, origin: url.path, store: nil)
            } catch {
                fail("Couldn't read \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }

    /// Asks for a store link and installs from it.
    func askForStoreLink() {
        let alert = NSAlert()
        alert.messageText = "Add an Extension from a Store"
        alert.informativeText = "Paste a link to the extension's page in the Chrome Web Store, Microsoft Edge Add-ons or Firefox Add-ons."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.placeholderString = "https://chromewebstore.google.com/detail/…"
        if let link = frontStoreLink, let url = BrowserStore.shared.frontURL { field.stringValue = url.absoluteString; _ = link }
        alert.accessoryView = field
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let link = ExtensionStoreLink.parse(field.stringValue) else {
            fail("That isn't a link to an extension in the Chrome Web Store, Edge Add-ons or Firefox Add-ons.")
            return
        }
        Task { await addFromStore(link) }
    }

    /// Returns whether it was added (or updated).
    @discardableResult
    func addFromStore(_ link: ExtensionStoreLink) async -> Bool {
        guard Self.isSupported else { fail("Extensions need macOS 15.4 or later."); return false }
        status = "Downloading from \(link.store.name)…"
        defer { status = nil }
        do {
            guard var url = link.packageURL() else { throw URLError(.badURL) }
            if link.store == .firefox {
                let (info, _) = try await URLSession.shared.data(from: url)
                guard let xpi = ExtensionStoreLink.firefoxDownloadURL(fromAPIResponse: info) else {
                    throw NSError(domain: "Tabmap", code: 4, userInfo: [NSLocalizedDescriptionKey: "Firefox Add-ons didn't list a download for it."])
                }
                url = xpi
            }
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw NSError(domain: "Tabmap", code: http.statusCode, userInfo: [
                    NSLocalizedDescriptionKey: "\(link.store.name) answered with error \(http.statusCode). The extension may have been removed, or only works in that browser."])
            }
            if data.isEmpty {
                throw NSError(domain: "Tabmap", code: 5, userInfo: [NSLocalizedDescriptionKey: "\(link.store.name) won't hand this extension out. That usually means it was retired (Chrome no longer offers old Manifest V2 extensions such as classic uBlock Origin) or only installs in that browser."])
            }
            return await addPackage(data, origin: link.pageURL?.absoluteString, store: link)
        } catch {
            fail("Couldn't download it: \(error.localizedDescription)")
            return false
        }
    }

    func addSafari(_ candidate: SafariCandidate) {
        Task { await add(kind: .safari, path: candidate.path, origin: candidate.bundleID) }
    }

    private func packageFolder(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }

    /// Unpacks a .crx/.xpi/.zip into Tabmap's folder and adds it. A store extension that is already
    /// installed is replaced in place (an update), keeping its settings.
    @discardableResult
    private func addPackage(_ data: Data, origin: String?, store link: ExtensionStoreLink?) async -> Bool {
        let existing = link.flatMap { link in installed.first { $0.store == link.store && $0.storeID == link.id } }
        let id = existing?.id ?? UUID().uuidString
        let staging = root.appendingPathComponent(".unpack-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: staging) }
        do {
            let zip = try ExtensionPackage.zipPayload(of: data)
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            let zipURL = staging.appendingPathComponent("package.zip")
            try zip.write(to: zipURL)
            let contents = staging.appendingPathComponent("contents", isDirectory: true)
            try await Self.unzip(zipURL, to: contents)
            guard let manifestRoot = ExtensionPackage.manifestRoot(in: contents) else {
                throw NSError(domain: "Tabmap", code: 6, userInfo: [NSLocalizedDescriptionKey: "There is no manifest.json inside."])
            }
            // Signatures and store metadata are for the store's browser; WebKit doesn't need them.
            try? fm.removeItem(at: manifestRoot.appendingPathComponent("_metadata"))
            guard await confirm(kind: .package, path: manifestRoot.path, updating: existing) else { return false }
            let destination = packageFolder(id)
            try? fm.removeItem(at: destination)
            try fm.moveItem(at: manifestRoot, to: destination)
            commit(InstalledExtension(id: id, kind: .package, path: destination.path, name: existing?.name ?? "",
                                      version: "", enabled: true, pinned: existing?.pinned ?? false,
                                      store: link?.store, storeID: link?.id, origin: origin,
                                      addedAt: existing?.addedAt ?? Date()))
            return true
        } catch ExtensionPackage.Failure.notAPackage {
            fail("That isn't a .crx, .xpi or .zip extension package.")
        } catch {
            fail("Couldn't add it: \(error.localizedDescription)")
        }
        return false
    }

    private func add(kind: InstalledExtension.Kind, path: String, origin: String?) async {
        if let existing = installed.first(where: { $0.path == path }) {
            fail("“\(existing.name)” is already added.")
            return
        }
        guard await confirm(kind: kind, path: path, updating: nil) else { return }
        commit(InstalledExtension(kind: kind, path: path, name: "", version: "", origin: origin))
    }

    private func commit(_ record: InstalledExtension) {
        if let index = installed.firstIndex(where: { $0.id == record.id }) {
            installed[index] = record
        } else {
            installed.append(record)
        }
        save()
        refreshSafariCandidates()
        guard #available(macOS 15.4, *) else { return }
        startIfNeeded()
        Task { await loadRecord(record) }
    }

    /// Shows what the extension asks for, and what won't work, before adding it.
    private func confirm(kind: InstalledExtension.Kind, path: String, updating existing: InstalledExtension?) async -> Bool {
        guard #available(macOS 15.4, *) else { fail("Extensions need macOS 15.4 or later."); return false }
        let preview: ExtensionRuntime.Preview
        do {
            preview = try await ExtensionRuntime.preview(kind: kind, path: path)
        } catch {
            fail("WebKit couldn't read this extension: \(error.localizedDescription)")
            return false
        }
        let alert = NSAlert()
        alert.messageText = existing == nil ? "Add “\(preview.name)”?" : "Update “\(preview.name)” to \(preview.version)?"
        var lines: [String] = []
        if !preview.sites.isEmpty {
            lines.append("It can read and change pages on " + preview.sites.prefix(6).joined(separator: ", ")
                         + (preview.sites.count > 6 ? " and \(preview.sites.count - 6) more." : "."))
        }
        let notable = preview.permissions.filter { !["storage", "unlimitedStorage", "alarms", "contextMenus", "menus", "activeTab", "i18n"].contains($0) }
        if !notable.isEmpty { lines.append("It also uses: " + notable.joined(separator: ", ") + ".") }
        if !preview.limitations.isEmpty {
            lines.append("")
            lines.append("Won't work in Tabmap:")
            lines += preview.limitations.map { "• " + $0 }
        }
        if !preview.errors.isEmpty {
            lines.append("")
            lines.append("WebKit noted:")
            lines += preview.errors.prefix(4).map { "• " + $0 }
        }
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: existing == nil ? "Add" : "Update")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func fail(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Extension not added"
        alert.informativeText = message
        alert.runModal()
    }

    private static func unzip(_ zip: URL, to destination: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = ["-x", "-k", zip.path, destination.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { process in
                if process.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: NSError(domain: "Tabmap", code: Int(process.terminationStatus),
                                                          userInfo: [NSLocalizedDescriptionKey: "The package couldn't be unzipped."]))
                }
            }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
    }

    // MARK: Safari extensions on this Mac

    /// Asks the system for every Safari web extension that apps on this Mac carry.
    func refreshSafariCandidates() {
        let taken = Set(installed.map(\.path))
        Task.detached(priority: .utility) {
            let found = Self.findSafariExtensions()
            await MainActor.run {
                let fresh = found.filter { !taken.contains($0.path) }
                if fresh != self.safariCandidates { self.safariCandidates = fresh }
            }
        }
    }

    nonisolated private static func findSafariExtensions() -> [SafariCandidate] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
        process.arguments = ["-m", "-A", "-v", "-p", "com.apple.Safari.web-extension"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        var seen = Set<String>()
        var result: [SafariCandidate] = []
        for line in text.split(separator: "\n") {
            // "    com.example.ext(1.0)\tUUID\tdate\t/Applications/Example.app/Contents/PlugIns/Example Extension.appex"
            let fields = line.split(separator: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let path = fields.last, path.hasSuffix(".appex"), !seen.contains(path),
                  FileManager.default.fileExists(atPath: path) else { continue }
            seen.insert(path)
            var bundleID = fields.first ?? ""
            if let paren = bundleID.firstIndex(of: "(") { bundleID = String(bundleID[..<paren]) }
            bundleID = bundleID.trimmingCharacters(in: CharacterSet(charactersIn: "+-! "))
            let appURL = URL(fileURLWithPath: path).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let appName = FileManager.default.displayName(atPath: appURL.path).replacingOccurrences(of: ".app", with: "")
            result.append(SafariCandidate(path: path, bundleID: bundleID, appName: appName))
        }
        return result.sorted { $0.appName.localizedCaseInsensitiveCompare($1.appName) == .orderedAscending }
    }
}

/// An NSMenuItem that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func run() { handler() }
}
