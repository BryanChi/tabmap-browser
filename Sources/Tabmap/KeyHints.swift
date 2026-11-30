import AppKit
import SwiftUI
import TabMapCore

// Key hints: tap the leader key on its own (⌘ by default; ⌥ held is the map switcher, HoldSwitcher.swift) and letters appear next to the things
// they trigger: the address bar (which opens to show its hint), back, reload, the map button, the
// dock apps (1–9), the tabs in the map. Each hint also shows the action's own shortcut, if it has
// one. Things with no button on screen (new row, find, bookmarks…) are listed in a small card.
//
// Holding the leader key with anything else (⌥-click, ⌥-scroll, ⌥-swipe, ⌥T) never arms hints:
// only a quick press and release with nothing in between does. Esc, a click, the leader key
// again, or a few seconds without a key put the hints away.
//
// Views mark where a hint goes with `.keyHintSpot(id)`. Frames are only measured while hints show.

/// The key that brings up the hints when tapped on its own.
enum HintLeader: String, CaseIterable, Identifiable {
    case command, option, rightOption, control, rightCommand, off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .command: return "⌘ Command (either)"
        case .option: return "⌥ Option (either)"
        case .rightOption: return "Right ⌥ Option"
        case .control: return "⌃ Control"
        case .rightCommand: return "Right ⌘ Command"
        case .off: return "Off"
        }
    }

    /// Key codes of the physical keys that count.
    var keyCodes: Set<UInt16> {
        switch self {
        case .command: return [55, 54]
        case .option: return [58, 61]
        case .rightOption: return [61]
        case .control: return [59, 62]
        case .rightCommand: return [54]
        case .off: return []
        }
    }

    var flag: NSEvent.ModifierFlags {
        switch self {
        case .option, .rightOption: return .option
        case .control: return .control
        case .command, .rightCommand: return .command
        case .off: return []
        }
    }
}

/// Which view a spot belongs to, so hints on the page and in the full map never mix.
enum HintScope: Equatable { case page, map }

/// Where a hint sits against the thing it belongs to.
enum HintEdge: Equatable {
    /// Under it; `belowFar` one row lower, for neighbours too close for two hints side by side.
    case below, belowFar, above, trailing, topLeading

    var alignment: Alignment {
        switch self {
        case .below, .belowFar: return .top
        case .above: return .bottom
        case .trailing: return .leading
        case .topLeading: return .topLeading
        }
    }

    func point(for r: CGRect) -> CGPoint {
        switch self {
        case .below: return CGPoint(x: r.midX, y: r.maxY + 5)
        case .belowFar: return CGPoint(x: r.midX, y: r.maxY + 31)
        case .above: return CGPoint(x: r.midX, y: r.minY - 5)
        case .trailing: return CGPoint(x: r.maxX + 5, y: r.midY)
        case .topLeading: return CGPoint(x: r.minX + 7, y: r.minY + 7)
        }
    }
}

/// A view that can carry a hint, and where it is in the window.
struct HintSpot: Equatable {
    let id: String
    let scope: HintScope
    let edge: HintEdge
    let rect: CGRect
}

struct HintSpots: PreferenceKey {
    static var defaultValue: [HintSpot] = []
    static func reduce(value: inout [HintSpot], nextValue: () -> [HintSpot]) { value += nextValue() }
}

/// One thing a key can do while hints show.
struct HintCommand: Identifiable {
    let code: String
    let title: String
    /// The view the hint sits beside; nil, or no such view on screen, lists it in the card.
    let spot: String?
    let shortcut: ShortcutAction?
    let run: @MainActor () -> Void
    var id: String { code }
}

/// Where the hints and the listed commands go right now.
struct HintPlan {
    struct Placed: Identifiable {
        let id: String
        let command: HintCommand
        let edge: HintEdge
        let rect: CGRect
    }
    var placed: [Placed] = []
    var listed: [HintCommand] = []
}

/// What changes while hints show (measured spots, letters typed so far). Kept apart from
/// `KeyHints.active` so the views that only mark spots don't redraw on every key.
@MainActor
final class HintBoard: ObservableObject {
    @Published fileprivate(set) var spots: [HintSpot] = []
    @Published fileprivate(set) var typed = ""

    func update(_ new: [HintSpot]) {
        if new != spots { spots = new }
    }
}

@MainActor
final class KeyHints: ObservableObject {
    static let shared = KeyHints()
    static let space = "keyHintRoot"
    static let leaderKey = "hintLeaderKey"

    /// A press longer than this is a hold, not a tap.
    private static let tapLimit: TimeInterval = 0.45
    /// Hints put themselves away after this long without a key.
    private static let timeout: TimeInterval = 8

    @Published private(set) var active = false
    let board = HintBoard()

    private var monitor: Any?
    private var resignObserver: Any?
    /// When the leader key went down on its own; cleared by anything else happening meanwhile.
    private var leaderDownAt: Date?
    /// `activityCount()` when the leader key went down.
    private var leaderActivity: UInt32 = 0

    /// Key presses, clicks and scrolls in the whole session so far, as counted by the window server.
    private static func activityCount() -> UInt32 {
        let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        return types.reduce(UInt32(0)) { $0 &+ CGEventSource.counterForEventType(.combinedSessionState, eventType: $1) }
    }
    private var timer: Task<Void, Never>?

    var leader: HintLeader {
        HintLeader(rawValue: UserDefaults.standard.string(forKey: Self.leaderKey) ?? "") ?? .command
    }

    private init() {}

    func start() {
        guard monitor == nil else { return }
        // ⌥ moved to the hold-to-fly map switcher (2026-11-20): a stored ⌥ leader becomes ⌘ once.
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: "hintLeaderMovedToCommand") {
            defaults.set(true, forKey: "hintLeaderMovedToCommand")
            if defaults.string(forKey: Self.leaderKey) == HintLeader.option.rawValue {
                defaults.set(HintLeader.command.rawValue, forKey: Self.leaderKey)
            }
        }
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .scrollWheel, .magnify, .swipe,
                                           .leftMouseDown, .rightMouseDown, .otherMouseDown]
        monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in KeyHints.shared.cancel() }
        }
    }

    // MARK: Events

    private func handle(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .flagsChanged:
            flagsChanged(event)
            return event
        case .keyDown:
            leaderDownAt = nil
            guard active else { return event }
            return key(event) ? nil : event
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            leaderDownAt = nil
            if active { cancel() }
            return event
        default:
            // Scrolling or a gesture with the key held (⌥-scroll, ⌥-swipe) is not a tap.
            // Scrolling while hints show is fine: the map can be scrolled to reach more tabs.
            leaderDownAt = nil
            return event
        }
    }

    private func flagsChanged(_ event: NSEvent) {
        let leader = leader
        guard leader != .off else { leaderDownAt = nil; return }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if leader.keyCodes.contains(event.keyCode) && flags == leader.flag {
            leaderDownAt = Date()   // down, on its own
            leaderActivity = Self.activityCount()
            return
        }
        if flags.isEmpty, leader.keyCodes.contains(event.keyCode), let down = leaderDownAt {
            leaderDownAt = nil      // up again, with nothing else in between
            guard Date().timeIntervalSince(down) < Self.tapLimit else { return }
            // Any key, click or scroll while it was held makes it a chord (⌘W, ⌘-click…), even when
            // another handler swallowed that event before it reached this monitor.
            guard Self.activityCount() == leaderActivity else { return }
            active ? cancel() : activate()
            return
        }
        leaderDownAt = nil          // another modifier joined in: a chord, not a tap
    }

    /// A key while hints show. True when it was used up.
    private func key(_ event: NSEvent) -> Bool {
        if event.keyCode == 53 { cancel(); return true }                    // esc
        if event.keyCode == 51 {                                            // delete: undo a letter
            if !board.typed.isEmpty { board.typed.removeLast() }
            restartTimer()
            return true
        }
        // A real shortcut (⌘L…) or a navigation key: hints step aside and the key does its job.
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              !KeyCombo.special.contains(where: { $0.code == event.keyCode }),
              let typed = event.characters(byApplyingModifiers: [])?.lowercased(), typed.count == 1,
              let scalar = typed.unicodeScalars.first, !CharacterSet.controlCharacters.contains(scalar)
        else {
            cancel()
            return false
        }
        let next = board.typed + typed
        let all = commands()
        if let hit = all.first(where: { $0.code == next }) {
            cancel()
            hit.run()
        } else if all.contains(where: { $0.code.hasPrefix(next) }) {
            board.typed = next
            restartTimer()
        } else {
            NSSound.beep()
            restartTimer()
        }
        return true
    }

    func activate() {
        guard let window = BrowserStore.shared.window, NSApp.keyWindow === window else { return }
        board.typed = ""
        active = true
        restartTimer()
    }

    func cancel() {
        timer?.cancel()
        timer = nil
        leaderDownAt = nil
        guard active else { return }
        active = false
        board.typed = ""
        board.update([])
    }

    private func restartTimer() {
        timer?.cancel()
        timer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.cancel()
        }
    }

    // MARK: Commands

    private var scope: HintScope { BrowserStore.shared.overviewShown ? .map : .page }

    /// The window's content area: spots outside it are scrolled away.
    private var bounds: CGRect {
        CGRect(origin: .zero, size: BrowserStore.shared.window?.contentView?.bounds.size ?? .zero)
    }

    private func visibleSpots() -> [HintSpot] {
        let scope = scope
        let bounds = bounds
        return board.spots.filter { spot in
            spot.scope == scope && spot.rect.width > 1 && spot.rect.height > 1
                && bounds.contains(CGPoint(x: spot.rect.midX, y: spot.rect.midY))
        }
    }

    /// Everything a key can do here and now: fixed letters first, then a code for each tab in view.
    func commands() -> [HintCommand] {
        let store = BrowserStore.shared
        var list: [HintCommand] = []
        func add(_ code: String, _ title: String, _ spot: String? = nil, _ shortcut: ShortcutAction? = nil,
                 _ run: @escaping @MainActor () -> Void) {
            list.append(HintCommand(code: code, title: title, spot: spot, shortcut: shortcut, run: run))
        }

        if scope == .map {
            add("e", "Back to the page", nil, .showMap) { store.toggleOverview() }
            add("t", "New row", nil, .newTrail) { store.newTrail() }
            add("u", "Reopen closed tab", nil, .reopenClosed) { store.reopenLastClosed() }
            add("b", "Bookmarks", nil, .showBookmarks) { BookmarkStore.shared.toggleBoard() }
            add("j", "AI panel", nil, .aiPanel) { AIPanel.shared.toggle() }
        } else {
            add("l", "Address bar", "address", .openLocation) { store.focusAddress() }
            add("[", "Back", "back", .back) { store.goBack() }
            add("]", "Forward", "forward", .forward) { store.goForward() }
            add("r", "Reload", "reload", .reload) { store.reload() }
            if ReaderController.shared.canShow {
                add("m", "Reader", "reader", .reader) { ReaderController.shared.toggle() }
            }
            if PictureInPicture.shared.frontHasVideo {
                add("p", "Picture in picture", "pip", .pictureInPicture) { PictureInPicture.shared.toggleFront() }
            }
            if TranslateFeature.canTranslate {
                add("y", "Translate page", "translate", .translatePage) { TranslateFeature.toggle() }
            }
            if SiteRules.siteKey(for: store.frontURL) != nil {
                add("z", "Site settings and zoom", "site", .siteSettings) { SiteSettingsButton.openPanel() }
            }
            add("x", "Screenshot", nil, .screenshotVisible) { PageCapture.screenshotVisible() }
            add("s", store.sidebarShown ? "Unpin map sidebar" : "Pin map sidebar", "sidebar", .pinSidebar) {
                store.sidebarShown.toggle()
            }
            add("e", "Tab map", "map", .showMap) { store.toggleOverview() }
            add("t", "New row", nil, .newTrail) { store.newTrail() }
            add("n", "New tab in this row", nil, .newTabInTrail) { store.newTabInTrail() }
            add("u", "Reopen closed tab", nil, .reopenClosed) { store.reopenLastClosed() }
            add("f", "Find in page", nil, .find) { FindController.shared.open() }
            add("d", "Bookmark this page", nil, .bookmarkPage) { BookmarkStore.shared.bookmarkFrontPage() }
            add("b", "Bookmarks", nil, .showBookmarks) { BookmarkStore.shared.toggleBoard() }
            add("o", "Downloads", nil, .downloads) { DownloadStore.shared.togglePanel() }
            add("j", "AI panel", nil, .aiPanel) { AIPanel.shared.toggle() }
        }

        // Dock apps answer to their number, like ⌘1…⌘9.
        let dock = AppDock.shared
        for (index, app) in dock.shelf.apps.prefix(9).enumerated() {
            let title = dock.page(app.id).map { UnreadBadge.stripping($0.displayTitle) } ?? app.title
            add("\(index + 1)", title.isEmpty ? (app.home.host ?? "App") : title, "dock:\(index + 1)",
                ShortcutAction.dockApps[index]) { dock.show(app.id) }
        }

        // Tabs in view (map cards, or the pinned sidebar's chips): codes from the letters left over,
        // home row first, two letters each once there are more tabs than letters.
        let taken = Set(list.map(\.code))
        let letters = Array("asdfghjklqwertyuiopzxcvbnm").map(String.init).filter { !taken.contains($0) }
        var seen = Set<String>()
        let tabs = visibleSpots()
            .filter { $0.id.hasPrefix("tab:") && seen.insert($0.id).inserted }
            .sorted { ($0.rect.minY.rounded(), $0.rect.minX) < ($1.rect.minY.rounded(), $1.rect.minX) }
        let codes = Self.codes(count: tabs.count, letters: letters)
        for (spot, code) in zip(tabs, codes) {
            guard let id = UUID(uuidString: String(spot.id.dropFirst(4))) else { continue }
            let title = store.map.tab(id)?.displayTitle ?? "Tab"
            add(code, title, spot.id) { store.choose(id) }
        }
        return list
    }

    static func codes(count: Int, letters: [String]) -> [String] {
        guard !letters.isEmpty else { return [] }
        if count <= letters.count { return Array(letters.prefix(count)) }
        var result: [String] = []
        outer: for first in letters {
            for second in letters {
                result.append(first + second)
                if result.count == count { break outer }
            }
        }
        return result
    }

    /// The commands matching what has been typed, each beside its view or in the card.
    func plan() -> HintPlan {
        var plan = HintPlan()
        let spots = visibleSpots()
        for command in commands() where command.code.hasPrefix(board.typed) {
            let matches = command.spot.map { id in spots.filter { $0.id == id } } ?? []
            if matches.isEmpty {
                // A tab scrolled out of view simply has no hint; anything else is listed.
                if command.spot?.hasPrefix("tab:") != true { plan.listed.append(command) }
            } else {
                for (n, spot) in matches.enumerated() {
                    plan.placed.append(.init(id: "\(command.code)#\(n)", command: command, edge: spot.edge, rect: spot.rect))
                }
            }
        }
        return plan
    }
}

// MARK: Marking spots

extension View {
    /// Marks this view as the place for the hint of the command whose spot is `id`.
    func keyHintSpot(_ id: String, scope: HintScope = .page, edge: HintEdge = .below) -> some View {
        modifier(KeyHintSpotModifier(id: id, scope: scope, edge: edge))
    }
}

private struct KeyHintSpotModifier: ViewModifier {
    @ObservedObject private var hints = KeyHints.shared
    let id: String
    let scope: HintScope
    let edge: HintEdge

    func body(content: Content) -> some View {
        content.background {
            if hints.active {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: HintSpots.self,
                        value: [HintSpot(id: id, scope: scope, edge: edge,
                                         rect: proxy.frame(in: .named(KeyHints.space)))])
                }
            }
        }
    }
}

/// Collects the spots under it and draws the hints over everything. Goes on the window's root view.
struct KeyHintLayer: ViewModifier {
    func body(content: Content) -> some View {
        content
            .overlay { KeyHintOverlay() }
            .coordinateSpace(name: KeyHints.space)
            .onPreferenceChange(HintSpots.self) { spots in
                Task { @MainActor in KeyHints.shared.board.update(spots) }
            }
            .onAppear { KeyHints.shared.start() }
    }
}

// MARK: Drawing

private struct KeyHintOverlay: View {
    struct Item: Identifiable {
        let placed: HintPlan.Placed
        let combo: KeyCombo?
        var point: CGPoint
        var id: String { placed.id }
    }

    /// Roughly how wide a badge draws, to keep neighbours apart.
    static func width(_ code: String, _ combo: KeyCombo?) -> CGFloat {
        let cap = max(18, 10 + 8 * CGFloat(code.count))
        guard let combo else { return cap + 6 }
        return cap + 5 + 7.5 * CGFloat(combo.display.count) + 10
    }

    /// Badges hanging under things that sit close together (back, forward, reload in the island)
    /// would overlap: each run of overlapping badges in a line is laid out side by side instead,
    /// centred on where they wanted to be.
    static func spread(_ placed: [HintPlan.Placed], _ shortcuts: Shortcuts) -> [Item] {
        var items = placed.map { p in
            Item(placed: p, combo: p.command.shortcut.flatMap { shortcuts.combo($0) }, point: p.edge.point(for: p.rect))
        }
        let gap: CGFloat = 4
        let lineIndices = items.indices.filter { [.below, .above].contains(items[$0].placed.edge) }
        var lines: [[Int]] = []
        for i in lineIndices.sorted(by: { items[$0].point.y < items[$1].point.y }) {
            if let last = lines.last?.last, items[last].placed.edge == items[i].placed.edge,
               abs(items[last].point.y - items[i].point.y) < 6 {
                lines[lines.count - 1].append(i)
            } else {
                lines.append([i])
            }
        }
        for line in lines {
            let sorted = line.sorted { items[$0].point.x < items[$1].point.x }
            var runs: [[Int]] = []
            var runEnd = -CGFloat.infinity
            for i in sorted {
                let w = width(items[i].placed.command.code, items[i].combo)
                if !runs.isEmpty, items[i].point.x - w / 2 < runEnd + gap {
                    runs[runs.count - 1].append(i)
                } else {
                    runs.append([i])
                }
                let run = runs[runs.count - 1]
                let total = run.reduce(0) { $0 + width(items[$1].placed.command.code, items[$1].combo) } + gap * CGFloat(run.count - 1)
                let centre = run.reduce(0) { $0 + items[$1].point.x } / CGFloat(run.count)
                runEnd = centre + total / 2
            }
            for run in runs where run.count > 1 {
                let widths = run.map { width(items[$0].placed.command.code, items[$0].combo) }
                let total = widths.reduce(0, +) + gap * CGFloat(run.count - 1)
                var x = run.reduce(0) { $0 + items[$1].point.x } / CGFloat(run.count) - total / 2
                for (i, w) in zip(run, widths) {
                    items[i].point.x = x + w / 2
                    x += w + gap
                }
            }
        }
        return items
    }
    @ObservedObject private var hints = KeyHints.shared
    @ObservedObject private var board = KeyHints.shared.board
    @ObservedObject private var shortcuts = Shortcuts.shared

    var body: some View {
        ZStack(alignment: .topLeading) {
            if hints.active {
                let plan = hints.plan()
                ForEach(Self.spread(plan.placed, shortcuts)) { item in
                    HintBadge(command: item.placed.command, typed: board.typed, combo: item.combo)
                        .frame(width: 0, height: 0, alignment: item.placed.edge.alignment)
                        .position(item.point)
                }
                if !plan.listed.isEmpty {
                    HintCard(commands: plan.listed, typed: board.typed)
                        // In the map it waits in the bottom-right corner, clear of the cards; on a page it sits
                        // centred above the dock pill and its number badges, which slide up while hints show.
                        .frame(maxWidth: .infinity, maxHeight: .infinity,
                               alignment: BrowserStore.shared.overviewShown ? .bottomTrailing : .bottom)
                        .padding(.trailing, BrowserStore.shared.overviewShown ? 20 : 0)
                        .padding(.bottom, BrowserStore.shared.overviewShown ? 72
                                 : AppDock.shared.shelf.apps.isEmpty ? 24 : 100)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
        .animation(.easeOut(duration: 0.12), value: hints.active)
    }
}

/// The key to press, and the action's own shortcut beside it.
private struct HintBadge: View {
    let command: HintCommand
    let typed: String
    let combo: KeyCombo?

    var body: some View {
        HStack(spacing: 5) {
            HintKeyCap(code: command.code, typed: typed)
            if let combo {
                Text(combo.display)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundColor(.white.opacity(0.7))
            }
        }
        .padding(.leading, 3)
        .padding(.trailing, combo == nil ? 3 : 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.black))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.28), lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 7, y: 2)
        .shadow(color: .black.opacity(0.25), radius: 1)
        .fixedSize()
        .transition(.scale(scale: 0.6).combined(with: .opacity))
    }
}

/// A letter on a little white key; letters already typed are greyed.
private struct HintKeyCap: View {
    let code: String
    let typed: String

    var body: some View {
        let done = String(code.prefix(typed.count)).uppercased()
        let rest = String(code.dropFirst(typed.count)).uppercased()
        (Text(done).foregroundColor(.black.opacity(0.3)) + Text(rest).foregroundColor(.black))
            .font(.system(size: 12, weight: .bold, design: .rounded))
            .padding(.horizontal, 5)
            .frame(minWidth: 18, minHeight: 18)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.white))
    }
}

/// Commands with nothing on screen to sit beside: new row, find, bookmarks…
private struct HintCard: View {
    let commands: [HintCommand]
    let typed: String
    @ObservedObject private var shortcuts = Shortcuts.shared

    var body: some View {
        let half = (commands.count + 1) / 2
        let columns = commands.count > 5 ? [Array(commands.prefix(half)), Array(commands.dropFirst(half))] : [commands]
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 22) {
                ForEach(columns.indices, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(columns[index]) { command in row(command) }
                    }
                }
            }
            Text("Press a key · esc to cancel")
                .font(.system(size: 10))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .mapGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .fixedSize()
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func row(_ command: HintCommand) -> some View {
        HStack(spacing: 8) {
            HintKeyCap(code: command.code, typed: typed)
                .shadow(color: .black.opacity(0.2), radius: 1, y: 0.5)
            Text(command.title)
                .font(.system(size: 12))
                .lineLimit(1)
            Spacer(minLength: 10)
            if let combo = command.shortcut.flatMap({ shortcuts.combo($0) }) {
                Text(combo.display)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundColor(.secondary)
            }
        }
        .frame(minWidth: 190)
    }
}

// MARK: Settings

/// Goes at the top of Settings → Shortcuts.
struct KeyHintSettingsSection: View {
    @AppStorage(KeyHints.leaderKey) private var leader = HintLeader.command.rawValue

    var body: some View {
        Section("Key hints") {
            Picker("Show key hints by tapping", selection: $leader) {
                ForEach(HintLeader.allCases) { Text($0.title).tag($0.rawValue) }
            }
            Text("Tap the key on its own, then press a letter shown beside a button, tab or dock app. Holding it with another key, a click or a scroll still works as usual. Esc, a click, or a few seconds without a key hides the hints.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
