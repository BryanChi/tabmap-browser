import AppKit
import SwiftUI
import TabMapCore

// Every keyboard shortcut in the app, in one place, so each can be changed in Settings → Shortcuts.
// Menu items take theirs with `.shortcut(.action)`; key handlers that are not menu items ask
// `Shortcuts.shared.matches(.action, event)`.

/// A key and its modifiers. `key` is a lowercase character, or one of the names in `special`.
struct KeyCombo: Codable, Hashable {
    var key: String
    var modifiers: UInt

    init(_ key: String, _ flags: NSEvent.ModifierFlags) {
        self.key = key
        self.modifiers = flags.intersection(Self.relevant).rawValue
    }

    static let relevant: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers) }

    /// Keys with no character of their own: key code, name, and the symbol shown for them.
    static let special: [(code: UInt16, name: String, symbol: String, equivalent: KeyEquivalent)] = [
        (123, "left", "←", .leftArrow), (124, "right", "→", .rightArrow),
        (126, "up", "↑", .upArrow), (125, "down", "↓", .downArrow),
        (51, "delete", "⌫", .delete), (117, "forwarddelete", "⌦", .deleteForward),
        (36, "return", "↩", .return), (76, "return", "↩", .return),
        (53, "escape", "⎋", .escape), (49, "space", "Space", .space), (48, "tab", "⇥", .tab),
        (115, "home", "↖", .home), (119, "end", "↘", .end),
        (116, "pageup", "⇞", .pageUp), (121, "pagedown", "⇟", .pageDown),
    ]

    /// The combo a key press makes, or nil for a press with no usable key (a bare modifier).
    init?(event: NSEvent) {
        if let special = Self.special.first(where: { $0.code == event.keyCode }) {
            self.init(special.name, event.modifierFlags)
            return
        }
        // The key's own character, as if no modifier were held: ⌥T is "t", not "†"; ⇧[ is "[".
        guard let base = event.characters(byApplyingModifiers: [])?.lowercased(), base.count == 1,
              let scalar = base.unicodeScalars.first, !CharacterSet.controlCharacters.contains(scalar)
        else { return nil }
        self.init(base, event.modifierFlags)
    }

    func matches(_ event: NSEvent) -> Bool {
        guard let pressed = KeyCombo(event: event) else { return false }
        return pressed == self
    }

    var display: String {
        var text = ""
        if flags.contains(.control) { text += "⌃" }
        if flags.contains(.option) { text += "⌥" }
        if flags.contains(.shift) { text += "⇧" }
        if flags.contains(.command) { text += "⌘" }
        if let special = Self.special.first(where: { $0.name == key }) { return text + special.symbol }
        return text + key.uppercased()
    }

    var keyEquivalent: KeyEquivalent? {
        if let special = Self.special.first(where: { $0.name == key }) { return special.equivalent }
        guard key.count == 1, let character = key.first else { return nil }
        return KeyEquivalent(character)
    }

    var eventModifiers: EventModifiers {
        var result: EventModifiers = []
        if flags.contains(.command) { result.insert(.command) }
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.control) { result.insert(.control) }
        if flags.contains(.shift) { result.insert(.shift) }
        return result
    }
}

enum ShortcutGroup: String, CaseIterable, Identifiable {
    case tabs = "Tabs and Rows"
    case row = "Current Row"
    case view = "View"
    case go = "Go"
    case map = "Tab Map"
    case page = "Page"
    case bookmarks = "Bookmarks"
    case profiles = "Profiles"
    case dock = "App Dock"
    case app = "Import"
    case develop = "Develop"
    var id: String { rawValue }
}

enum ShortcutAction: String, CaseIterable, Identifiable {
    // Tabs and rows
    case newTrail, newTabInTrail, newPrivateWindow, duplicateTab, openLocation, closeTab, reopenClosed, pinTab
    // The row in front
    case closeRow, sleepRow, keepRow, starRow, renameRow
    // Map rows order
    case sortLastUsed, sortCreated, sortManual, sortTimeSpent, sortMostTabs
    // Sound and the Web Inspector (TabAudio.swift)
    case muteTab, webInspector, javaScriptConsole, reloadIgnoringCache
    // More view
    case toggleTabBar, adBlockSite, historyMenu, closedRows, aiAddPage, aiAddLane, sleepBackgroundTabs
    // Import, profiles, dock peeks
    case importBrowser, importFiles, newProfile, editProfiles, dockOpenPeekAsTab, dockClosePeek
    // iCloud sync and the default browser (CloudSync.swift)
    case otherMacs, makeDefaultBrowser
    // View
    case showMap, downloads, pinSidebar, reload, reader, pictureInPicture
    case darkPagesSite, darkPagesEverywhere, blueLightFilter, aiPanel
    // Per-site page zoom and the site panel (SiteSettings.swift)
    case zoomIn, zoomOut, actualSize, siteSettings
    // Go
    case back, forward, tabLeft, tabRight, trailAbove, trailBelow
    case tab1, tab2, tab3, tab4, tab5, tab6, tab7, tab8, lastTab
    case keepInDock, sideBySide
    // Tab map overview
    case closeCardInMap, closeSelectedInMap
    // Page
    case find, findNext, findPrevious, readerBigger, readerSmaller, readerActualSize
    case translatePage, printPage, exportPDF, screenshotVisible, screenshotFullPage
    // Bookmarks
    case bookmarkPage, bookmarkRow, showBookmarks
    // Profiles
    case profile1, profile2, profile3, profile4, profile5, profile6, profile7, profile8, profile9
    // App dock
    case dockApp1, dockApp2, dockApp3, dockApp4, dockApp5, dockApp6, dockApp7, dockApp8, dockApp9

    var id: String { rawValue }

    var title: String {
        switch self {
        case .newTrail: return "New row"
        case .newTabInTrail: return "New tab in this row"
        case .newPrivateWindow: return "New private window"
        case .duplicateTab: return "Duplicate tab"
        case .openLocation: return "Open location"
        case .closeTab: return "Close tab"
        case .reopenClosed: return "Reopen closed tab"
        case .showMap: return "Show tab map"
        case .downloads: return "Downloads"
        case .pinSidebar: return "Pin map sidebar"
        case .reload: return "Reload page"
        case .reader: return "Show reader"
        case .pictureInPicture: return "Picture in picture"
        case .darkPagesSite: return "Dark pages on this site"
        case .darkPagesEverywhere: return "Dark pages everywhere"
        case .blueLightFilter: return "Blue light filter"
        case .aiPanel: return "AI panel"
        case .zoomIn: return "Zoom in (remembered per site)"
        case .zoomOut: return "Zoom out (remembered per site)"
        case .actualSize: return "Actual size"
        case .siteSettings: return "Site settings"
        case .back: return "Back"
        case .forward: return "Forward"
        case .tabLeft: return "Tab to the left"
        case .tabRight: return "Tab to the right"
        case .trailAbove: return "Row above"
        case .trailBelow: return "Row below"
        case .lastTab: return "Last tab in row"
        case .keepInDock: return "Keep tab in dock"
        case .sideBySide: return "View side by side"
        case .closeCardInMap: return "Close the card under the pointer"
        case .closeSelectedInMap: return "Close the selected card"
        case .find: return "Find in page"
        case .findNext: return "Find next"
        case .findPrevious: return "Find previous"
        case .readerBigger: return "Reader: bigger text"
        case .readerSmaller: return "Reader: smaller text"
        case .readerActualSize: return "Reader: default text size"
        case .translatePage: return "Translate page"
        case .printPage: return "Print"
        case .exportPDF: return "Export as PDF"
        case .screenshotVisible: return "Screenshot of visible area"
        case .screenshotFullPage: return "Full-page screenshot"
        case .bookmarkPage: return "Bookmark this page"
        case .bookmarkRow: return "Bookmark this row"
        case .showBookmarks: return "Show bookmarks"
        case .pinTab: return "Pin tab (never auto-close)"
        case .closeRow: return "Close row"
        case .sleepRow: return "Sleep row"
        case .keepRow: return "Keep row open"
        case .starRow: return "Star row"
        case .renameRow: return "Rename row"
        case .sortLastUsed: return "Sort rows: last used"
        case .sortCreated: return "Sort rows: created"
        case .sortManual: return "Sort rows: manual"
        case .sortTimeSpent: return "Sort rows: most time spent"
        case .sortMostTabs: return "Sort rows: most tabs"
        case .toggleTabBar: return "Show tab bar"
        case .adBlockSite: return "Block ads on this site"
        case .historyMenu: return "History of this tab"
        case .closedRows: return "Show history"
        case .sleepBackgroundTabs: return "Sleep background tabs"
        case .aiAddPage: return "AI panel: add this page"
        case .aiAddLane: return "AI panel: add this row"
        case .importBrowser: return "Import from another browser"
        case .importFiles: return "Import exported files"
        case .newProfile: return "New profile"
        case .editProfiles: return "Edit profiles"
        case .dockOpenPeekAsTab: return "Open the peek as a tab"
        case .dockClosePeek: return "Close the peek / leave the app"
        case .muteTab: return "Mute / unmute tab"
        case .webInspector: return "Show Web Inspector"
        case .javaScriptConsole: return "Show JavaScript console"
        case .reloadIgnoringCache: return "Reload ignoring cache"
        case .otherMacs: return "Rows on your other Macs"
        case .makeDefaultBrowser: return "Make Tabmap your default browser"
        default:
            if let n = tabNumber { return "Tab \(n) in row" }
            if let n = profileNumber { return "Profile \(n)" }
            if let n = dockNumber { return "App \(n) in dock" }
            return rawValue
        }
    }

    var group: ShortcutGroup {
        switch self {
        case .muteTab: return .tabs
        case .webInspector, .javaScriptConsole, .reloadIgnoringCache: return .develop
        case .newTrail, .newTabInTrail, .newPrivateWindow, .duplicateTab, .openLocation, .closeTab, .reopenClosed, .pinTab: return .tabs
        case .closeRow, .sleepRow, .keepRow, .starRow, .renameRow: return .row
        case .sortLastUsed, .sortCreated, .sortManual, .sortTimeSpent, .sortMostTabs: return .map
        case .toggleTabBar, .adBlockSite, .historyMenu, .closedRows, .aiAddPage, .aiAddLane, .sleepBackgroundTabs: return .view
        case .importBrowser, .importFiles, .makeDefaultBrowser: return .app
        case .otherMacs: return .view
        case .newProfile, .editProfiles: return .profiles
        case .dockOpenPeekAsTab, .dockClosePeek: return .dock
        case .showMap, .downloads, .pinSidebar, .reload, .reader, .pictureInPicture,
             .darkPagesSite, .darkPagesEverywhere, .blueLightFilter, .aiPanel: return .view
        case .zoomIn, .zoomOut, .actualSize, .siteSettings: return .view
        case .closeCardInMap, .closeSelectedInMap: return .map
        case .find, .findNext, .findPrevious, .readerBigger, .readerSmaller, .readerActualSize: return .page
        case .translatePage, .printPage, .exportPDF, .screenshotVisible, .screenshotFullPage: return .page
        case .bookmarkPage, .bookmarkRow, .showBookmarks: return .bookmarks
        default:
            if profileNumber != nil { return .profiles }
            if dockNumber != nil { return .dock }
            return .go
        }
    }

    static let tabs: [ShortcutAction] = [.tab1, .tab2, .tab3, .tab4, .tab5, .tab6, .tab7, .tab8, .lastTab]
    static let profiles: [ShortcutAction] = [.profile1, .profile2, .profile3, .profile4, .profile5,
                                             .profile6, .profile7, .profile8, .profile9]
    static let dockApps: [ShortcutAction] = [.dockApp1, .dockApp2, .dockApp3, .dockApp4, .dockApp5,
                                             .dockApp6, .dockApp7, .dockApp8, .dockApp9]

    private var tabNumber: Int? { Self.tabs.firstIndex(of: self).map { $0 + 1 } }
    private var profileNumber: Int? { Self.profiles.firstIndex(of: self).map { $0 + 1 } }
    private var dockNumber: Int? { Self.dockApps.firstIndex(of: self).map { $0 + 1 } }

    var defaultCombo: KeyCombo {
        switch self {
        case .newTrail: return KeyCombo("t", .command)
        case .newPrivateWindow: return KeyCombo("n", [.command, .shift])
        case .newTabInTrail: return KeyCombo("t", .option)
        case .duplicateTab: return KeyCombo("d", [.command, .shift])
        case .openLocation: return KeyCombo("l", .command)
        case .closeTab: return KeyCombo("w", .command)
        case .reopenClosed: return KeyCombo("t", [.command, .shift])
        case .showMap: return KeyCombo("e", .command)
        case .downloads: return KeyCombo("l", [.command, .option])
        case .pinSidebar: return KeyCombo("s", [.command, .shift])
        case .closedRows: return KeyCombo("y", .command)
        case .reload: return KeyCombo("r", .command)
        case .reader: return KeyCombo("r", [.command, .shift])
        case .pictureInPicture: return KeyCombo("p", [.command, .option])
        case .darkPagesSite: return KeyCombo("n", [.command, .option])
        case .darkPagesEverywhere: return KeyCombo("", [])
        case .blueLightFilter: return KeyCombo("n", [.command, .option, .shift])
        case .aiPanel: return KeyCombo("j", .command)
        case .zoomIn: return KeyCombo("=", .command)
        case .zoomOut: return KeyCombo("-", .command)
        case .actualSize: return KeyCombo("0", .command)
        case .back: return KeyCombo("[", .command)
        case .forward: return KeyCombo("]", .command)
        case .tabLeft: return KeyCombo("left", [.command, .option])
        case .tabRight: return KeyCombo("right", [.command, .option])
        case .trailAbove: return KeyCombo("up", [.command, .option])
        case .trailBelow: return KeyCombo("down", [.command, .option])
        case .keepInDock: return KeyCombo("p", [.command, .shift])
        case .sideBySide: return KeyCombo("\\", .command)
        case .closeCardInMap: return KeyCombo("w", .command)
        case .closeSelectedInMap: return KeyCombo("delete", .command)
        case .find: return KeyCombo("f", .command)
        case .findNext: return KeyCombo("g", .command)
        case .findPrevious: return KeyCombo("g", [.command, .shift])
        case .readerBigger: return KeyCombo("=", .command)
        case .readerSmaller: return KeyCombo("-", .command)
        case .readerActualSize: return KeyCombo("0", .command)
        case .translatePage: return KeyCombo("l", [.command, .shift])
        case .printPage: return KeyCombo("p", .command)
        case .exportPDF: return KeyCombo("s", [.command, .option])
        case .screenshotVisible: return KeyCombo("2", [.command, .shift])
        case .screenshotFullPage: return KeyCombo("2", [.command, .option, .shift])
        case .bookmarkPage: return KeyCombo("d", .command)
        case .bookmarkRow: return KeyCombo("b", [.command, .shift])
        case .showBookmarks: return KeyCombo("b", .command)
        case .dockOpenPeekAsTab: return KeyCombo("return", .command)
        case .dockClosePeek: return KeyCombo("w", .command)
        case .muteTab: return KeyCombo("m", [.control, .command])
        case .webInspector: return KeyCombo("i", [.command, .option])
        case .javaScriptConsole: return KeyCombo("c", [.command, .option])
        case .reloadIgnoringCache: return KeyCombo("r", [.command, .option])
        case .otherMacs: return KeyCombo("o", [.command, .shift])
        default:
            if let n = tabNumber { return KeyCombo("\(n)", .control) }
            if let n = profileNumber { return KeyCombo("\(n)", [.control, .command]) }
            if let n = dockNumber { return KeyCombo("\(n)", .command) }
            return KeyCombo("", [])
        }
    }

    /// Actions that only work in one place, so sharing a key with an action elsewhere is fine:
    /// in the map overview ⌘W closes a card, on a page it closes the tab.
    var context: String {
        switch self {
        case .closeCardInMap, .closeSelectedInMap: return "map"
        case .dockOpenPeekAsTab, .dockClosePeek: return "dockFront"
        // Same keys as the reader's text size: the reader takes them while it is showing.
        case .zoomIn, .zoomOut, .actualSize: return "page"
        default: break
        }
        switch group {
        case .dock: return "dock"
        default: return self == .readerBigger || self == .readerSmaller || self == .readerActualSize ? "reader" : "app"
        }
    }
}

@MainActor
final class Shortcuts: ObservableObject {
    static let shared = Shortcuts()
    private static let defaultsKey = "shortcutOverrides"

    /// Changed shortcuts by action. A combo with an empty key means the shortcut was removed.
    @Published private(set) var overrides: [String: KeyCombo] = [:]

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let saved = try? JSONDecoder().decode([String: KeyCombo].self, from: data) {
            overrides = saved
        }
    }

    func combo(_ action: ShortcutAction) -> KeyCombo? {
        let combo = overrides[action.rawValue] ?? action.defaultCombo
        return combo.key.isEmpty ? nil : combo
    }

    func matches(_ action: ShortcutAction, _ event: NSEvent) -> Bool {
        combo(action)?.matches(event) ?? false
    }

    func isDefault(_ action: ShortcutAction) -> Bool { overrides[action.rawValue] == nil }

    func set(_ combo: KeyCombo?, for action: ShortcutAction) {
        let value = combo ?? KeyCombo("", [])
        overrides[action.rawValue] = value == action.defaultCombo ? nil : value
        save()
    }

    func reset(_ action: ShortcutAction) {
        overrides[action.rawValue] = nil
        save()
    }

    func resetAll() {
        overrides = [:]
        save()
    }

    /// Other actions on the same keys that would fire in the same place.
    func conflicts(of action: ShortcutAction) -> [ShortcutAction] {
        guard let mine = combo(action) else { return [] }
        return ShortcutAction.allCases.filter { other in
            other != action && combo(other) == mine
                && (other.context == action.context || other.context == "app" || action.context == "app")
                && !Self.sharedOnPurpose(action, other)
        }
    }

    /// ⌘W closes a card in the map and a tab elsewhere; ⌘1… pick a dock app, ⌃⌘1… a profile.
    private static func sharedOnPurpose(_ a: ShortcutAction, _ b: ShortcutAction) -> Bool {
        let pair: Set<ShortcutAction> = [a, b]
        return pair == [.closeTab, .closeCardInMap] || pair == [.closeTab, .dockClosePeek]
    }

    /// Keys macOS or every Mac app already uses for something else.
    static func systemUse(of combo: KeyCombo) -> String? {
        guard combo.flags == .command || combo.flags == [.command, .shift] else { return nil }
        let names: [String: String] = [
            "q": "Quit", "h": "Hide", ",": "Settings", "m": "Minimize", "c": "Copy", "v": "Paste",
            "x": "Cut", "a": "Select All", "z": "Undo", "`": "Cycle Windows", "tab": "Switch Apps",
            "space": "Spotlight",
        ]
        if combo.flags == [.command, .shift] {
            if ["3", "4", "5"].contains(combo.key) { return "Screenshots" }
            return combo.key == "z" ? "Redo" : nil
        }
        return names[combo.key]
    }

    private func save() {
        if overrides.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.defaultsKey)
        } else if let data = try? JSONEncoder().encode(overrides) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

// MARK: Menu items

/// Gives a menu item the action's current shortcut, or none when it was removed.
struct ShortcutModifier: ViewModifier {
    @ObservedObject private var shortcuts = Shortcuts.shared
    let action: ShortcutAction

    func body(content: Content) -> some View {
        if let combo = shortcuts.combo(action), let key = combo.keyEquivalent {
            content.keyboardShortcut(key, modifiers: combo.eventModifiers)
        } else {
            content
        }
    }
}

extension View {
    func shortcut(_ action: ShortcutAction) -> some View {
        modifier(ShortcutModifier(action: action))
    }

    /// For views shared between a menu and elsewhere: no shortcut when `action` is nil.
    @ViewBuilder
    func shortcut(_ action: ShortcutAction?) -> some View {
        if let action { modifier(ShortcutModifier(action: action)) } else { self }
    }
}

// MARK: Settings

struct ShortcutsSettingsView: View {
    @ObservedObject private var shortcuts = Shortcuts.shared

    var body: some View {
        VStack(spacing: 0) {
            Form {
                KeyHintSettingsSection()
                ForEach(ShortcutGroup.allCases) { group in
                    Section(group.rawValue) {
                        ForEach(ShortcutAction.allCases.filter { $0.group == group && $0.isAvailable }) { action in
                            ShortcutRow(action: action)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Text("Click a shortcut, then press the new keys. ⌫ removes it, esc cancels.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                Spacer()
                Button("Reset All") { shortcuts.resetAll() }
                    .disabled(shortcuts.overrides.isEmpty)
            }
            .padding(12)
        }
        .frame(width: 600, height: 640)
    }
}

private struct ShortcutRow: View {
    @ObservedObject private var shortcuts = Shortcuts.shared
    let action: ShortcutAction

    var body: some View {
        let conflicts = shortcuts.conflicts(of: action)
        let system = shortcuts.combo(action).flatMap(Shortcuts.systemUse(of:))
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(action.title)
                Spacer()
                ShortcutRecorder(action: action)
                Button {
                    shortcuts.reset(action)
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .buttonStyle(.borderless)
                .help("Back to \(action.defaultCombo.display)")
                .opacity(shortcuts.isDefault(action) ? 0 : 1)
                .disabled(shortcuts.isDefault(action))
            }
            if !conflicts.isEmpty {
                warning("Also set for \(conflicts.map { "“\($0.title)”" }.joined(separator: ", ")). Only one of them will work.")
            } else if let system {
                warning("macOS uses this for \(system).")
            }
        }
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 11))
            .foregroundColor(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Shows an action's keys; click it and press new ones to change them.
private struct ShortcutRecorder: View {
    @ObservedObject private var shortcuts = Shortcuts.shared
    let action: ShortcutAction
    @State private var recording = false
    @State private var monitor: Any?

    var body: some View {
        Button {
            recording ? stop() : start()
        } label: {
            Text(label)
                .font(.system(size: 12, weight: recording ? .regular : .medium, design: .rounded))
                .foregroundColor(recording ? .accentColor : (shortcuts.combo(action) == nil ? .secondary : .primary))
                .frame(minWidth: 86)
                .padding(.vertical, 3)
                .padding(.horizontal, 6)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.primary.opacity(recording ? 0.02 : 0.07))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(recording ? Color.accentColor : Color.clear, lineWidth: 1.5)
                )
        }
        .buttonStyle(.plain)
        .onDisappear { stop() }
    }

    private var label: String {
        if recording { return "Press keys…" }
        return shortcuts.combo(action)?.display ?? "None"
    }

    private func start() {
        stop()
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { event in
            guard recording else { return event }
            if event.type == .leftMouseDown {
                // A click anywhere else ends recording without a change.
                stop()
                return event
            }
            let flags = event.modifierFlags.intersection(KeyCombo.relevant)
            if flags.isEmpty, event.keyCode == 53 { stop(); return nil } // esc: cancel
            if flags.isEmpty, event.keyCode == 51 || event.keyCode == 117 { // delete: remove
                shortcuts.set(nil, for: action)
                stop()
                return nil
            }
            guard let combo = KeyCombo(event: event) else { return nil }
            // A plain letter would fire while typing, so a shortcut needs ⌘, ⌥ or ⌃
            // (function and navigation keys aside).
            let isSpecial = KeyCombo.special.contains { $0.name == combo.key }
            guard !combo.flags.intersection([.command, .option, .control]).isEmpty || isSpecial else {
                NSSound.beep()
                return nil
            }
            shortcuts.set(combo, for: action)
            stop()
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = false
    }
}

// MARK: Actions with no button of their own in a menu before

@MainActor
extension BrowserStore {
    /// The row of the tab in front.
    var frontRowID: TrailID? {
        guard let id = map.activeTabID, let loc = map.locate(id) else { return nil }
        return map.trails[loc.trail].id
    }

    /// Runs a row action on the row in front; beeps when there is none.
    func withFrontRow(_ action: (TrailID) -> Void) {
        guard let row = frontRowID else { NSSound.beep(); return }
        action(row)
    }

    /// Renaming happens in the row's header, so the map has to be in view for it.
    func renameFrontRow() {
        withFrontRow { row in
            if !overviewShown && !sidebarShown { toggleOverview() }
            RowControls.shared.startRename(row)
        }
    }

    func sortRows(_ order: RowOrder) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.86)) {
            updateSettings { $0.rowOrder = order }
        }
    }
}

extension AIPanel {
    /// Opens the panel if needed, then adds the page or the row to the chat.
    func addFromShortcut(_ scope: Scope) {
        if mode != .open { set(.open) }
        add(scope)
    }
}

extension ShortcutAction {
    static let sortOrders: [(ShortcutAction, RowOrder)] = [
        (.sortLastUsed, .lastUsed), (.sortCreated, .created), (.sortManual, .manual),
        (.sortTimeSpent, .timeSpent), (.sortMostTabs, .mostTabs),
    ]
}
