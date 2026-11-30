import AppKit
import os
import SwiftUI
import TabMapCore

// Hold ⌥ to fly over the map.
//
// Press ⌥ on its own and the page shrinks at once onto its card in the middle of the window,
// with every other open tab on its spot in the map around it. The pointer hides and moving the
// mouse (or two fingers on the trackpad) moves the camera over the map. The tiles sit edge to
// edge; the one nearest the middle grows like a fisheye, its row taller and its column wider,
// pushing the others aside rather than covering them. Lane names ride on the left of each row and
// stick to the window's left edge. The zoom fits the map to the window (within limits) and can be
// changed while flying: pinch, mouse wheel, + and −, 0 for automatic. Let go of ⌥ and the page
// of the middle tile grows back to fill the window.
//
// Key hints moved to ⌘ (KeyHints.swift), so ⌥ is this switcher's alone and flies on key-down, with
// no hold delay. ⌥ keeps its usual jobs (⌥-click, ⌥-scroll, ⌥-swipe, ⌥T) by bailing out: a key,
// click, scroll or gesture within `bailWindow` of flying, before the camera has moved, zooms
// straight back into the page and lets that event through to its usual handler. Later, or once
// moved: esc goes back to where you were, return or a click opens the middle card at once, arrows
// step one card, two fingers pan, and other keys are swallowed.

@MainActor
final class HoldSwitcher: ObservableObject {
    static let shared = HoldSwitcher()
    static let enabledKey = "holdOptionSwitcher"

    /// For this long after ⌥ goes down, a key, click, scroll or gesture (before the camera moved)
    /// cancels the flight and goes on to its usual job, so ⌥-click, ⌥-scroll and ⌥T still work.
    static let bailWindow: TimeInterval = 0.35
    /// Mouse travel, in points, that still counts as a jiggle rather than flying somewhere.
    private static let jiggle: CGFloat = 4

    /// A tile at zoom 1, in points. Tiles sit edge to edge.
    static let cardSize = CGSize(width: 208, height: 130)
    /// Zoom limits: the automatic zoom stays within `autoZoom`, a manual one within `zoomRange`.
    private static let autoZoom: ClosedRange<CGFloat> = 0.45...1.0
    private static let zoomRange: ClosedRange<CGFloat> = 0.25...1.6
    /// The middle tile grows to at least this wide (and at least 1.5×), at most 3×.
    private static let focusWidth: CGFloat = 320
    /// Mouse travel, in points, that moves one tile across and one row down, at any zoom, so the
    /// hand learns the distances.
    private static let mouseTile = CGSize(width: 80, height: 64)
    /// Notches: the camera stays on a tile until the hand is this far (in tiles) past its middle,
    /// then catches up to the edge by the time the hand reaches it.
    private static let notch: CGFloat = 0.2

    struct Card: Identifiable {
        let id: TabID
        /// A tab of the map, or…
        var tab: MapTab?
        /// …an app in the dock (the top row, drawn as its icon), or…
        var app: DockApp?
        /// …the "+" just left of a lane's first tab: a new tab in that lane.
        var newIn: TrailID?
        let row: Int
        let column: Int
    }

    /// The manual zoom, kept for the next flight (`0` puts it back to automatic).
    static let zoomKey = "holdSwitcherZoom"
    private static let dockLane = TrailID()

    struct Lane: Identifiable {
        let id: TrailID
        let name: String
        let row: Int
        /// Tabs (or apps) in the lane.
        var count = 0
    }

    /// The switcher's layer is up (also while zooming in and out).
    @Published private(set) var shown = false
    @Published private(set) var cards: [Card] = []
    @Published private(set) var lanes: [Lane] = []
    /// The spot of the map in the middle of the window, in tiles (x: column, y: row).
    @Published private(set) var camera: CGPoint = .zero
    /// Tile size relative to `cardSize`.
    @Published private(set) var zoom: CGFloat = 1
    @Published private(set) var focused: TabID?
    /// T, or letting go on a lane's "+": the field for a new tab in that lane shows over the "+".
    @Published private(set) var newTabLane: TrailID?
    /// ⌥T on a tab: the new tab goes just left of it (nil: at the end of the lane, from its "+").
    @Published private(set) var newTabBefore: TabID?
    /// While typing for ⌥T: the open slot the new tab will fill (its row, and the column it takes);
    /// that tab and the rest of its lane slide one tile right to make room.
    private var insertSlot: (row: Int, column: Int)?
    /// Suggestions for that field, apart from the island's and the map's.
    let suggestions = AddressSuggestions()

    private enum Phase { case idle, flying, typing, landing }
    private var phase = Phase.idle
    /// When the current flight started.
    private var flyStart: CFTimeInterval = 0
    /// Mouse travel since flying, in points.
    private var travel: CGFloat = 0
    /// The camera has been moved on purpose (past a jiggle, or by a scroll, arrow or zoom).
    private var moved = false
    /// This landing is a bail-out: events go on to the page instead of being swallowed.
    private var bailing = false
    /// The tile the flight started on: the current tab, or the dock app that was in front.
    private var origin: TabID?
    /// The map's current tab when the flight started; its page is the one that zooms.
    private var originTab: TabID?
    /// Where the camera and zoom are heading; they ease after them.
    private var target: CGPoint = .zero
    /// Where the hand has moved the camera to, in tiles, before the notches.
    private var hand: CGPoint = .zero
    private var zoomTarget: CGFloat = 1
    private var fittedZoom: CGFloat = 1
    private var columns = 1
    private var lastInput: CFTimeInterval = 0
    private var ticker: Timer?
    private var lastTick: CFTimeInterval = 0
    private var cursorHidden = false
    private var monitor: Any?
    private var observers: [Any] = []
    /// The last event handled, so an event seen by several monitors counts once.
    private weak var lastEvent: NSEvent?
    private var lastEventResult = false

    private var store: BrowserStore { BrowserStore.shared }

    private var enabled: Bool {
        (UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool) ?? true
    }

    /// The name of the lane the middle tile is in, when it has one.
    var focusedLaneName: String? {
        guard let row = focusedRow else { return nil }
        return lanes.first { $0.row == row }?.name
    }

    var focusedRow: Int? { insertSlot?.row ?? cards.first { $0.id == focused }?.row }

    /// The camera is ours: moving with the pointer, or landing.
    var isUp: Bool { phase == .flying || phase == .landing }

    private init() {}

    func start() {
        guard monitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .keyUp, .mouseMoved, .leftMouseDragged,
                                           .rightMouseDragged, .otherMouseDragged,
                                           .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                           .scrollWheel, .magnify, .swipe, .rotate]
        monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            HoldSwitcher.shared.owns(event) ? nil : event
        }
        let center = NotificationCenter.default
        for name in [NSWindow.didResignKeyNotification, NSApplication.didResignActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { HoldSwitcher.shared.interrupted() }
            })
        }
    }

    // MARK: Events

    /// Handles `event` if it belongs to the switcher. True when it was used up. Safe to call from
    /// several monitors for the same event: it only acts the first time.
    func owns(_ event: NSEvent) -> Bool {
        if event === lastEvent { return lastEventResult }
        let result = handle(event)
        lastEvent = event
        lastEventResult = result
        return result
    }

    private func handle(_ event: NSEvent) -> Bool {
        switch phase {
        case .idle:
            if event.type == .flagsChanged { optionChanged(event) }
            return false
        case .typing:
            // The new-tab field has the keys and the pointer; gestures don't reach the map behind.
            return [.scrollWheel, .magnify, .swipe, .rotate].contains(event.type)
        case .landing:
            // ⌥ again before the page is back: fly again, from where the zoom is.
            if event.type == .flagsChanged, !bailing, optionDownAlone(event), canFly() {
                fly(turningBack: true)
                return false
            }
            // Nothing reaches the page until it is back, unless this was a bail-out: then ⌥ is
            // doing its usual job (⌥-scroll, ⌥-drag) and the rest of it must get through.
            if bailing { return false }
            return event.type != .flagsChanged
        case .flying:
            return flyingEvent(event)
        }
    }

    private func optionChanged(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift, .function])
        let optionKey = event.keyCode == 58 || event.keyCode == 61
        // ⌥ down on its own: fly right away.
        if optionKey, flags == .option, canFly() { fly() }
    }

    /// The switcher's own keys: esc, return, enter, arrows, + − 0.
    private static let ownKeys: Set<UInt16> = [53, 36, 76, 123, 124, 125, 126, 24, 27, 69, 78, 29, 82, 13, 17]

    /// Early on, before the camera moved, ⌥ is more likely the start of ⌥-click, ⌥-scroll, ⌥T…
    private func shouldBail(_ event: NSEvent) -> Bool {
        guard !moved, CACurrentMediaTime() - flyStart < Self.bailWindow else { return false }
        switch event.type {
        case .keyDown:
            return !Self.ownKeys.contains(event.keyCode)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .swipe:
            return true
        case .scrollWheel:
            // The tail of an earlier fling is not a new gesture.
            return event.momentumPhase.isEmpty
        default:
            return false
        }
    }

    private func flyingEvent(_ event: NSEvent) -> Bool {
        if shouldBail(event) {
            bail()
            return false
        }
        switch event.type {
        case .flagsChanged:
            if !event.modifierFlags.contains(.option) { land(on: focused) }
            return false
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            travel += hypot(event.deltaX, event.deltaY)
            if travel >= Self.jiggle { moved = true }
            move(tiles: CGSize(width: event.deltaX / Self.mouseTile.width, height: event.deltaY / Self.mouseTile.height))
            return true
        case .scrollWheel:
            if !event.momentumPhase.isEmpty { return true }
            moved = true
            if event.hasPreciseScrollingDeltas {
                // Two fingers drag the map like a sheet under them.
                let w = Self.cardSize.width * zoom, h = Self.cardSize.height * zoom
                move(tiles: CGSize(width: -event.scrollingDeltaX * 1.2 / w, height: -event.scrollingDeltaY * 1.2 / h))
            } else {
                // A mouse wheel zooms (the mouse itself already moves the camera).
                zoomBy(pow(1.1, event.scrollingDeltaY))
            }
            return true
        case .magnify:
            moved = true
            zoomBy(1 + event.magnification)
            return true
        case .leftMouseDown:
            land(on: focused)
            return true
        case .keyDown:
            switch event.keyCode {
            case 53: land(on: origin)                       // esc: back where you were
            case 36, 76: land(on: focused)                  // return, enter
            case 123: step(dx: -1, dy: 0)
            case 124: step(dx: 1, dy: 0)
            case 125: step(dx: 0, dy: 1)
            case 126: step(dx: 0, dy: -1)
            case 24, 69: moved = true; zoomBy(1.25)       // + (= key, keypad +)
            case 27, 78: moved = true; zoomBy(0.8)        // − (- key, keypad −)
            case 29, 82:                                    // 0: back to the automatic zoom
                zoomTarget = fittedZoom
                UserDefaults.standard.removeObject(forKey: Self.zoomKey)
            case 13: moved = true; closeFocused()           // W: close the middle tab
            case 17: moved = true; newTab(inLaneOf: focused) // T: a new tab in this lane
            default: break
            }
            return true
        default:
            return true
        }
    }

    // MARK: Starting

    private static let log = Logger(subsystem: "Tabmap", category: "HoldSwitcher")

    private func canFly() -> Bool {
        func no(_ reason: String) -> Bool {
            Self.log.notice("⌥ switcher not starting: \(reason, privacy: .public)")
            return false
        }
        guard enabled else { return no("turned off") }
        guard NSApp.isActive, let window = store.window, NSApp.keyWindow === window else { return no("window not key") }
        if window.attachedSheet != nil { return no("sheet") }
        // Typing somewhere (address, AI panel, search): ⌥ belongs to the text.
        // `addressEditing` alone isn't enough: after ⏎ the field keeps focus while the typed page
        // loads, though the island has folded away. Only a field still on screen counts.
        if typing(in: window) { return no(store.addressEditing ? "editing address" : "typing in a text field") }
        if store.overviewShown { return no("overview") }
        if BookmarkStore.shared.boardShown { return no("bookmarks board") }
        guard let stage = GestureNavigator.shared.stage, stage.window != nil else { return no("no stage") }
        // A page still loading is fine; only an empty map has nothing to fly over.
        if store.map.activeTabID == nil && AppDock.shared.shelf.apps.isEmpty { return no("no tabs") }
        return true
    }

    /// A text field that is really there and being typed in. The field editor a field leaves behind
    /// when it goes away (the address island folds up as a typed address starts loading) doesn't count.
    private func typing(in window: NSWindow) -> Bool {
        guard let text = window.firstResponder as? NSTextView, text.isEditable else { return false }
        let owner: NSView? = text.isFieldEditor ? (text.delegate as? NSView) : text
        guard let owner, owner.window === window, !owner.isHiddenOrHasHiddenAncestor else { return false }
        return !owner.visibleRect.isEmpty && owner.alphaValue > 0.01
    }

    private var viewSize: CGSize {
        store.window?.contentView?.bounds.size ?? CGSize(width: 1200, height: 800)
    }

    private func optionDownAlone(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift, .function])
        return (event.keyCode == 58 || event.keyCode == 61) && flags == .option
    }

    private func fly(turningBack: Bool = false) {
        buildCards()
        guard !cards.isEmpty else { phase = .idle; return }
        flyStart = CACurrentMediaTime()
        travel = 0
        moved = false
        bailing = false
        originTab = store.map.activeTabID
        origin = originTab
        if let app = AppDock.shared.frontID {
            // Flying from a dock app: start on its icon, with the map's page behind.
            origin = app
            AppDock.shared.sendToBack()
        }
        let start = cards.first { $0.id == origin } ?? cards.first { $0.tab != nil } ?? cards[0]
        camera = spot(start)
        target = camera
        hand = camera
        focused = start.id
        // Fit the whole map in the window when it is small enough; never smaller than readable.
        let rows = (cards.map(\.row).max() ?? 0) + 1
        let size = viewSize
        let fit = min(size.width * 0.92 / (CGFloat(columns + 1) * Self.cardSize.width),
                      size.height * 0.84 / (CGFloat(rows) * Self.cardSize.height))
        fittedZoom = min(max(fit, Self.autoZoom.lowerBound), Self.autoZoom.upperBound)
        // A zoom picked by hand last time wins over the fitted one.
        let saved = UserDefaults.standard.double(forKey: Self.zoomKey)
        let initial = saved > 0 ? min(max(CGFloat(saved), Self.zoomRange.lowerBound), Self.zoomRange.upperBound) : fittedZoom
        zoom = initial
        zoomTarget = initial
        phase = .flying
        lastInput = CACurrentMediaTime()

        // The hold is not a tap: no hints when ⌥ comes up.
        KeyHints.shared.cancel()
        store.prepareOverview()
        hideCursor()
        shown = true
        startTicker()

        let navigator = GestureNavigator.shared
        if let originTab, let card = cards.first(where: { $0.id == originTab }) {
            navigator.cardFrames[originTab] = rect(of: card, in: size)
        }
        if turningBack, navigator.switcherTurnBack(tab: originTab) {
            // The page shrinks again from wherever it had grown to.
        } else if !navigator.switcherZoomOut(tab: originTab) {
            // The page could not shrink right now (a pinch or swipe is running): just show the map.
            GestureNavigator.shared.stage?.isHidden = true
        }
    }

    private func buildCards() {
        var cards: [Card] = []
        var lanes: [Lane] = []
        let layout = store.mapLayout(matching: "")
        let open = layout.open.filter(\.hasOpenTabs)
        var columns = 1
        // The dock's apps make the top row.
        let apps = AppDock.shared.shelf.apps
        let first = apps.isEmpty ? 0 : 1
        if !apps.isEmpty {
            columns = apps.count
            for (c, app) in apps.enumerated() {
                cards.append(Card(id: app.id, app: app, row: 0, column: c))
            }
            lanes.append(Lane(id: Self.dockLane, name: "Dock", row: 0, count: apps.count))
        }
        for (i, trail) in open.enumerated() {
            let r = i + first
            let tabs = trail.openTabs
            columns = max(columns, tabs.count)
            for (c, tab) in tabs.enumerated() {
                cards.append(Card(id: tab.id, tab: tab, row: r, column: c))
            }
            // Past the lane's first tab, to the left: a "+" for a new tab in this lane.
            cards.append(Card(id: trail.id, newIn: trail.id, row: r, column: -1))
            var name = trail.name ?? ""
            if name.isEmpty { name = tabs.first?.url?.host.map { $0.replacingOccurrences(of: "www.", with: "") } ?? "" }
            if !name.isEmpty { lanes.append(Lane(id: trail.id, name: name, row: r, count: tabs.count)) }
        }
        self.cards = cards
        self.lanes = lanes
        self.columns = columns
    }

    // MARK: Geometry

    private func spot(_ card: Card) -> CGPoint { CGPoint(x: CGFloat(card.column), y: CGFloat(card.row)) }

    /// How much the middle tile grows at the current zoom.
    var focusScale: CGFloat {
        min(3, max(1.5, Self.focusWidth / (Self.cardSize.width * zoom)))
    }

    /// The fisheye: where a map position `x` tiles from the camera lands, in tiles. Tiles within one
    /// of the camera grow (by up to `focusScale`) and push the rest outwards; all stay edge to edge.
    /// It is x plus (scale − 1) times the integral of a smoothstep bump of width 1.
    private func warp(_ x: CGFloat) -> CGFloat {
        let a = min(abs(x), 1)
        let s = 1 - a
        let integral = 0.5 - (s * s * s - s * s * s * s / 2)
        return x + (focusScale - 1) * (x < 0 ? -integral : integral)
    }

    /// A tile's frame in the window (origin top left), as drawn and as the page zoom wants it.
    func rect(of card: Card, in size: CGSize) -> CGRect {
        rect(row: card.row, column: layoutColumn(card), in: size)
    }

    /// The column a tile is drawn in: its own, or one further right when ⌥T opened a slot before it.
    private func layoutColumn(_ card: Card) -> CGFloat {
        if let slot = insertSlot, card.tab != nil, card.row == slot.row, card.column >= slot.column {
            return CGFloat(card.column + 1)
        }
        return CGFloat(card.column)
    }

    /// The open slot ⌥T made for the new tab, on screen.
    func insertSlotRect(in size: CGSize) -> CGRect? {
        insertSlot.map { rect(row: $0.row, column: CGFloat($0.column), in: size) }
    }

    /// Where a lane's first tab starts on screen (its left edge), for the lane's name tag.
    func laneStart(_ row: Int, in size: CGSize) -> CGFloat {
        rect(row: row, column: 0, in: size).minX
    }

    private func rect(row: Int, column: CGFloat, in size: CGSize) -> CGRect {
        let w = Self.cardSize.width * zoom, h = Self.cardSize.height * zoom
        let c = column - camera.x, r = CGFloat(row) - camera.y
        let x0 = size.width / 2 + w * warp(c - 0.5), x1 = size.width / 2 + w * warp(c + 0.5)
        let y0 = size.height / 2 + h * warp(r - 0.5), y1 = size.height / 2 + h * warp(r + 0.5)
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// The top of a row on screen, and its height.
    func rowSpan(_ row: Int, in size: CGSize) -> (top: CGFloat, height: CGFloat) {
        let h = Self.cardSize.height * zoom
        let r = CGFloat(row) - camera.y
        let y0 = size.height / 2 + h * warp(r - 0.5), y1 = size.height / 2 + h * warp(r + 0.5)
        return (y0, y1 - y0)
    }

    /// How near the camera is to a tile: 1 on it, 0 from 1.5 tiles away.
    func nearness(of card: Card) -> CGFloat {
        let d = hypot(CGFloat(card.column) - camera.x, CGFloat(card.row) - camera.y)
        return max(0, min(1, 1 - d / 1.5))
    }

    /// Tiles that may be on screen (the fisheye only pushes tiles outwards, so this is generous).
    func visibleCards(in size: CGSize) -> [Card] {
        let w = Self.cardSize.width * zoom, h = Self.cardSize.height * zoom
        let halfColumns = size.width / 2 / w + 1, halfRows = size.height / 2 / h + 1
        return cards.filter { card in
            abs(layoutColumn(card) - camera.x) < halfColumns && abs(CGFloat(card.row) - camera.y) < halfRows
        }
    }

    // MARK: Flying

    private func move(tiles delta: CGSize) {
        guard phase == .flying, !cards.isEmpty else { return }
        lastInput = CACurrentMediaTime()
        let rows = CGFloat(cards.map(\.row).max() ?? 0)
        hand.x = min(max(hand.x + delta.width, -1.45), CGFloat(columns - 1) + 0.45)
        hand.y = min(max(hand.y + delta.height, -0.45), rows + 0.45)
        target = CGPoint(x: Self.notched(hand.x), y: Self.notched(hand.y))
    }

    /// Flat around each tile's middle, steeper in between, so each tile is a step you can feel.
    private static func notched(_ x: CGFloat) -> CGFloat {
        let n = x.rounded()
        let d = x - n
        guard abs(d) > notch else { return n }
        return n + (d < 0 ? -1 : 1) * (abs(d) - notch) / (0.5 - notch) * 0.5
    }

    /// A tiny click on a Force Touch trackpad as the middle tile changes.
    private func haptic(for id: TabID?) {
        guard id != nil, phase == .flying else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    private func zoomBy(_ factor: CGFloat) {
        guard factor.isFinite, factor > 0 else { return }
        zoomTarget = min(max(zoomTarget * factor, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        UserDefaults.standard.set(Double(zoomTarget), forKey: Self.zoomKey)
        lastInput = CACurrentMediaTime()
    }

    /// Arrows: the next tile that way (up and down keep the column as far as the row reaches).
    private func step(dx: Int, dy: Int) {
        guard phase == .flying, let current = cards.first(where: { $0.id == focused }) else { return }
        let next: Card?
        if dx != 0 {
            next = cards.first { $0.row == current.row && $0.column == current.column + dx }
        } else {
            let row = cards.filter { $0.row == current.row + dy }
            next = row.first { $0.column == current.column } ?? row.max { $0.column < $1.column }
        }
        guard let next else { NSSound.beep(); return }
        moved = true
        target = spot(next)
        hand = target
        lastInput = CACurrentMediaTime()
    }

    private func startTicker() {
        ticker?.invalidate()
        lastTick = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { _ in
            MainActor.assumeIsolated { HoldSwitcher.shared.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    private func tick() {
        let now = CACurrentMediaTime()
        let dt = CGFloat(min(0.05, now - lastTick))
        lastTick = now
        guard phase == .flying else { return }
        // ⌥ came up without us hearing it (another window took the keys): land.
        if !NSEvent.modifierFlags.contains(.option) {
            land(on: focused)
            return
        }
        // Resting: drift onto the nearest tile, so it ends up square in the middle.
        if now - lastInput > 0.14, let card = cards.first(where: { $0.id == focused }) {
            let k = 1 - exp(-dt * 7)
            let home = spot(card)
            hand.x += (home.x - hand.x) * k
            hand.y += (home.y - hand.y) * k
            target = CGPoint(x: Self.notched(hand.x), y: Self.notched(hand.y))
        }
        let k = 1 - exp(-dt * 16)
        var next = camera
        next.x += (target.x - camera.x) * k
        next.y += (target.y - camera.y) * k
        if abs(next.x - camera.x) > 0.0003 || abs(next.y - camera.y) > 0.0003 { camera = next }
        let z = zoom + (zoomTarget - zoom) * (1 - exp(-dt * 14))
        if abs(z - zoom) > 0.0005 { zoom = z }
        let nearest = nearestCard(to: camera)?.id
        if nearest != focused {
            focused = nearest
            haptic(for: nearest)
        }
    }

    private func nearestCard(to point: CGPoint) -> Card? {
        cards.min { a, b in
            hypot(CGFloat(a.column) - point.x, CGFloat(a.row) - point.y)
                < hypot(CGFloat(b.column) - point.x, CGFloat(b.row) - point.y)
        }
    }

    // MARK: Landing

    /// Opens `id`'s page, growing it out of its tile.
    private func land(on id: TabID?, from plusRect: CGRect? = nil) {
        guard phase == .flying || phase == .typing else { return }
        if phase == .flying, let lane = cards.first(where: { $0.id == id })?.newIn {
            // Letting go on a "+": type what to open there first.
            beginTyping(in: lane)
            return
        }
        newTabLane = nil
        newTabBefore = nil
        insertSlot = nil
        suggestions.clear()
        phase = .landing
        stopTicker()
        showCursor()
        var id = id ?? origin
        zoom = zoomTarget
        if let app = cards.first(where: { $0.id == id })?.app {
            // A dock app: it comes up in front at once, while the page behind settles back.
            if AppDock.shared.frontID != app.id { AppDock.shared.show(app.id) }
            id = originTab
        } else {
            AppDock.shared.sendToBack()
        }
        if let card = cards.first(where: { $0.id == id }) {
            // The map settles under the page so it grows from the middle.
            camera = spot(card)
            target = camera
            hand = camera
            focused = card.id
        }
        let navigator = GestureNavigator.shared
        if let id, let card = cards.first(where: { $0.id == id }) {
            navigator.cardFrames[id] = rect(of: card, in: viewSize)
        } else if let id, let plusRect {
            // A tab just opened from a "+": its page grows out of the "+".
            navigator.cardFrames[id] = plusRect
        }
        if let id, id != store.map.activeTabID {
            store.activate(id, commit: true)
        }
        navigator.switcherZoomIn(tab: id) { [weak self] in
            self?.finish()
        }
    }

    // MARK: New tab

    /// T: a new tab just left of the middle tab (or, on a "+", at the end of that lane).
    private func newTab(inLaneOf id: TabID?) {
        guard phase == .flying, let card = cards.first(where: { $0.id == id }) else { return }
        if let lane = card.newIn {
            beginTyping(in: lane)
            return
        }
        guard card.tab != nil, let lane = cards.first(where: { $0.newIn != nil && $0.row == card.row })?.newIn else {
            NSSound.beep()   // the dock row takes no tabs
            return
        }
        beginTyping(in: lane, before: card.id)
    }

    private func beginTyping(in lane: TrailID, before: TabID? = nil) {
        guard let home = cards.first(where: { $0.id == (before ?? lane) }) else { return }
        phase = .typing
        stopTicker()
        suggestions.clear()
        // Settle on the tile the field belongs to. For ⌥T on a tab, that tab and the ones after it
        // slide right, and the gap they leave (grown, in the middle) is where the new tab will be;
        // the tab itself loses its ring, so nothing reads as pointing at it.
        withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
            insertSlot = before == nil ? nil : (home.row, home.column)
            camera = spot(home)
            newTabBefore = before
            newTabLane = lane
            focused = before == nil ? home.id : nil
        }
        target = camera
        hand = camera
        showCursor()
    }

    /// Return in the field: the highlighted suggestion, or what was typed, resolved like the address bar.
    func submitNewTab(_ text: String) {
        guard phase == .typing else { return }
        if let i = suggestions.selected, suggestions.items.indices.contains(i) {
            pickNewTab(suggestions.items[i])
            return
        }
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty,
              let url = AddressInterpreter.url(from: typed, searchTemplate: store.map.settings.searchTemplate)
        else { cancelNewTab(); return }
        if url.host != nil { VisitStore.shared.markTyped(url) }
        openNewTab(url)
    }

    /// A suggestion: an open tab is gone to, anything else opens in the lane.
    func pickNewTab(_ item: AddressSuggestion) {
        guard phase == .typing else { return }
        if case .openTab(let id) = item.source, store.map.tab(id)?.isClosed == false {
            land(on: id)
            return
        }
        if item.url.host != nil { VisitStore.shared.markTyped(item.url) }
        openNewTab(item.url)
    }

    /// Esc, an empty Return or a click away: back where you were.
    func cancelNewTab() {
        guard phase == .typing else { return }
        land(on: origin)
    }

    private func openNewTab(_ url: URL) {
        guard let lane = newTabLane else { return }
        // As in the address bar: a page already in the map is gone to, unless ⌥ is held.
        let copy = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        if !copy, store.jumpToDuplicates, let existing = store.map.duplicate(of: url, from: nil) {
            land(on: existing)
            return
        }
        let before = newTabBefore
        let from = insertSlotRect(in: viewSize) ?? cards.first { $0.id == lane }.map { rect(of: $0, in: viewSize) }
        guard let id = store.newTabFromMap(inRow: lane, url: url, present: false) else {
            cancelNewTab()
            return
        }
        if let before { store.moveTab(id, to: .before(before)) }
        land(on: id, from: from)
    }

    /// Where the new-tab field goes: over the "+" tile, or (⌥T on a tab) in the slot opened for it.
    func newTabAnchor(in size: CGSize) -> (tile: CGRect, slot: Bool)? {
        guard let lane = newTabLane else { return nil }
        if let slot = insertSlotRect(in: size) { return (slot, true) }
        guard let card = cards.first(where: { $0.id == lane }) else { return nil }
        return (rect(of: card, in: size), false)
    }

    /// W: closes the middle tab and moves on to its neighbour. Dock apps stay (they leave the dock
    /// from the dock itself).
    private func closeFocused() {
        guard phase == .flying, let card = cards.first(where: { $0.id == focused }), card.tab != nil else {
            NSSound.beep()
            return
        }
        store.closeTab(card.id)
        if card.id == originTab {
            originTab = store.map.activeTabID
            if origin == card.id { origin = originTab }
        }
        let place = spot(card)
        withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) { buildCards() }
        guard !cards.isEmpty else {
            land(on: origin)
            return
        }
        // The tile that slid into the gap, else the nearest one.
        let next = cards.first { $0.row == card.row && $0.column == card.column && $0.tab != nil }
            ?? nearestCard(to: place)
        if let next {
            focused = next.id
            hand = spot(next)
            target = hand
        }
        lastInput = CACurrentMediaTime()
    }

    /// ⌥ was the start of something else (⌥-click, ⌥-scroll, ⌥T): straight back into the page,
    /// letting the event through.
    private func bail() {
        bailing = true
        land(on: origin)
    }

    private func finish() {
        phase = .idle
        newTabLane = nil
        newTabBefore = nil
        insertSlot = nil
        bailing = false
        shown = false
        cards = []
        lanes = []
        origin = nil
        originTab = nil
        focused = nil
        store.focusPage()
    }

    /// The window lost the keys while flying: put everything back.
    private func interrupted() {
        if phase == .flying { land(on: focused) }
        if phase == .typing { cancelNewTab() }
        showCursor()
    }

    // MARK: Cursor

    private func hideCursor() {
        guard !cursorHidden else { return }
        cursorHidden = true
        NSCursor.hide()
        // Keep the pointer still while the mouse moves, so it never runs into a screen edge;
        // the moves still arrive as deltas.
        CGAssociateMouseAndMouseCursorPosition(0)
    }

    private func showCursor() {
        guard cursorHidden else { return }
        cursorHidden = false
        CGAssociateMouseAndMouseCursorPosition(1)
        NSCursor.unhide()
    }
}

// MARK: Views

/// The map while flying: every open tab as an edge-to-edge tile, the middle one grown.
struct HoldSwitcherView: View {
    @EnvironmentObject private var store: BrowserStore
    @ObservedObject private var switcher = HoldSwitcher.shared

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack(alignment: .topLeading) {
                ForEach(switcher.visibleCards(in: size)) { card in
                    let frame = switcher.rect(of: card, in: size)
                    let focused = card.id == switcher.focused
                    Group {
                        if let tab = card.tab {
                            SwitcherCard(tab: tab,
                                         focused: focused,
                                         size: frame.size,
                                         image: store.snapshot(for: card.id),
                                         version: store.snapshotVersions[card.id] ?? 0)
                        } else if let app = card.app {
                            DockAppTile(app: app, focused: focused, size: frame.size)
                        } else {
                            PlusTile(focused: focused, typing: switcher.newTabLane == card.newIn && switcher.newTabBefore == nil,
                                     nearness: switcher.nearness(of: card), size: frame.size)
                        }
                    }
                        .zIndex(focused ? 1 : 0)
                        .position(x: frame.midX, y: frame.midY)
                }
                // Lane names on the left of their rows, kept on screen when the map runs off to the left.
                ForEach(switcher.lanes) { lane in
                    let span = switcher.rowSpan(lane.row, in: size)
                    if span.top < size.height, span.top + span.height > 0 {
                        // Inset in the first tab's top-left corner; it stays on screen when the lane
                        // runs off to the left.
                        let compact = span.height < 56
                        let inset: CGFloat = compact ? 4 : 7
                        let start = switcher.laneStart(lane.row, in: size)
                        LaneTag(name: lane.name, count: lane.count, current: lane.row == switcher.focusedRow,
                                compact: compact)
                            .alignmentGuide(.leading) { _ in -max(start + inset, 8) }
                            .alignmentGuide(.top) { _ in -(span.top + inset) }
                            .zIndex(2)
                    }
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .clipped()
            // A click beside the new-tab field puts it away.
            .contentShape(Rectangle())
            .onTapGesture { switcher.cancelNewTab() }
            .overlay(alignment: .topLeading) {
              // One top-left-aligned stack: the field and slot are placed by offsets from the corner.
              ZStack(alignment: .topLeading) {
                if let anchor = switcher.newTabAnchor(in: size) {
                    let tile = anchor.tile
                    let width = min(max(tile.width - 28, 280), 420, size.width - 16)
                    let left = min(max(tile.midX - width / 2, 8), size.width - width - 8)
                    // Pinned near the top of its tile, so it never moves as suggestions come and go;
                    // the list hangs down from it.
                    let top = min(max(tile.minY + 14, 8), size.height - 300)
                    // The rest of the map steps back while typing.
                    Color.black.opacity(0.5)
                        .frame(width: size.width, height: size.height)
                        .allowsHitTesting(false)
                        .transition(.asymmetric(insertion: .opacity, removal: .identity))
                    if anchor.slot {
                        // Where the new tab will go: the gap its neighbours made, drawn as an empty tab.
                        InsertSlot(size: tile.size)
                            .offset(x: tile.minX, y: tile.minY)
                            .transition(.opacity)
                    }
                    NewTabField(width: width)
                        .offset(x: left, y: top)
                        // Gone at once on Return, so nothing lingers over the page growing in.
                        .transition(.asymmetric(insertion: .opacity.combined(with: .scale(scale: 0.96)),
                                                removal: .identity))
                }
              }
              .frame(width: size.width, height: size.height, alignment: .topLeading)
            }
            .animation(.easeOut(duration: 0.14), value: switcher.newTabLane)
        }
        .background(MapBackdrop())
        .overlay(alignment: .bottom) {
            HStack(spacing: 8) {
                if let name = switcher.focusedLaneName {
                    Text(name).font(.system(size: 12, weight: .semibold))
                    Text("·").foregroundColor(.secondary)
                }
                Text(switcher.newTabLane != nil
                     ? "return to open · esc to go back"
                     : "release ⌥ to open · T new tab · W close · esc back · pinch or + − zoom")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
                .lineLimit(1)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .mapGlass(in: Capsule())
                .padding(.bottom, 26)
                .allowsHitTesting(false)
        }
        // Only the new-tab field takes the pointer; flying, the pointer is hidden anyway.
        .allowsHitTesting(switcher.newTabLane != nil)
    }
}

/// The field for a new tab, floating over its lane's "+".
private struct NewTabField: View {
    static let height: CGFloat = 38
    let width: CGFloat
    @State private var text = ""
    private var switcher: HoldSwitcher { HoldSwitcher.shared }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "plus.magnifyingglass")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.secondary)
                NativeTextField(
                    text: $text,
                    placeholder: "New tab: search or enter address",
                    fontSize: 14,
                    focusOnAppear: true,
                    onSubmit: { switcher.submitNewTab(text) },
                    onCancel: { switcher.cancelNewTab() },
                    complete: { VisitStore.shared.completion(for: $0) },
                    onTyped: { switcher.suggestions.typed($0) },
                    onMove: { switcher.suggestions.move($0) })
                    .frame(height: 22)
            }
            .padding(.horizontal, 14)
            .frame(width: width, height: Self.height)
            // Solid enough that the tiles and the "+" don't show through the text.
            .background(Capsule().fill(Color(nsColor: .windowBackgroundColor).opacity(0.92)))
            .mapGlass(in: Capsule(), interactive: true)
            .shadow(color: .black.opacity(0.45), radius: 14, y: 5)

            AddressSuggestionList(model: switcher.suggestions, width: width) { switcher.pickNewTab($0) }
        }
        .frame(width: width, alignment: .top)
        // Clicks on the field stay on the field.
        .contentShape(Rectangle())
        .onTapGesture {}
    }
}

/// A lane's "+", left of its first tab. Out of the way until the camera comes near: it grows and
/// brightens as it nears, and pops when it becomes the middle tile.
private struct PlusTile: View {
    let focused: Bool
    /// Its field is open over it: the glyph steps aside for the text.
    let typing: Bool
    /// 0 far away … 1 right on it.
    let nearness: CGFloat
    let size: CGSize
    @State private var pop = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: focused ? TabCard.corner : 0, style: .continuous)
        let t = nearness * nearness * (3 - 2 * nearness)
        let glyph = min(size.width, size.height) * (0.08 + 0.22 * t)
        ZStack {
            shape.fill(focused ? Color.accentColor.opacity(0.35) : Color.black.opacity(0.28 * t))
            Image(systemName: "plus")
                .font(.system(size: max(glyph, 1), weight: .semibold))
                .foregroundColor(.white.opacity(typing ? 0 : (focused ? 1 : 0.75 * t)))
                // The pop: a quick swell and bounce back when focus lands on it.
                .scaleEffect(pop ? 1.35 : 1)
        }
        .frame(width: size.width, height: size.height)
        .overlay(
            shape.strokeBorder(focused ? Color.accentColor : Color.white.opacity(0.1 * t),
                               lineWidth: focused ? 2.5 : 0.5)
        )
        .onChange(of: focused) { now in
            guard now else { return }
            withAnimation(.easeOut(duration: 0.09)) { pop = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.45)) { pop = false }
            }
        }
        .shadow(color: .black.opacity(focused ? 0.5 : 0), radius: focused ? 12 : 0, y: focused ? 4 : 0)
    }
}

/// A lane's name, tucked into its first tab's top-left corner: a small dark label with the tab
/// count, readable over any thumbnail; the lane the middle tile is in gets the accent colour.
private struct LaneTag: View {
    let name: String
    let count: Int
    let current: Bool
    let compact: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: compact ? 5 : 7, style: .continuous)
        HStack(alignment: .firstTextBaseline, spacing: compact ? 4 : 6) {
            Text(name)
                .font(.system(size: compact ? 10.5 : 12.5, weight: .semibold))
                .foregroundColor(.white)
                .lineLimit(1)
                .truncationMode(.tail)
            if !compact, count > 1 {
                Text("\(count)")
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundColor(.white.opacity(current ? 0.85 : 0.55))
            }
        }
        .frame(maxWidth: compact ? 160 : 220, alignment: .leading)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, compact ? 6 : 9)
        .padding(.vertical, compact ? 2.5 : 4.5)
        .background(shape.fill(current ? Color.accentColor : Color.black.opacity(0.74)))
        .background(shape.fill(.ultraThinMaterial).environment(\.colorScheme, .dark))
        .overlay(
            // A hairline that is lighter on top, so the label sits on the tile rather than in it.
            shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.32), .white.opacity(0.08)],
                                              startPoint: .top, endPoint: .bottom), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.45), radius: 5, y: 1.5)
        .animation(.easeOut(duration: 0.15), value: current)
    }
}

/// The empty place ⌥T opened in a lane for the new tab: a dashed outline in the accent colour,
/// with a faint fill, between the tiles that moved apart for it.
private struct InsertSlot: View {
    let size: CGSize
    @State private var breathe = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TabCard.corner, style: .continuous)
        ZStack {
            shape.fill(Color.accentColor.opacity(breathe ? 0.24 : 0.14))
            shape.fill(Color.black.opacity(0.35))
            shape.strokeBorder(Color.accentColor,
                               style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
        }
        .frame(width: max(size.width - 8, 0), height: max(size.height - 8, 0))
        .frame(width: size.width, height: size.height)
        .shadow(color: Color.accentColor.opacity(0.35), radius: 14)
        .onAppear {
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { breathe = true }
        }
    }
}

/// A dock app in the switcher's top row: just its icon (and name, when there is room).
private struct DockAppTile: View {
    let app: DockApp
    let focused: Bool
    let size: CGSize

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: focused ? TabCard.corner : 0, style: .continuous)
        let icon = min(size.width, size.height) * (focused ? 0.42 : 0.38)
        VStack(spacing: 6) {
            FaviconView(url: app.home, size: icon)
            if size.height >= 70 {
                Text(app.title.isEmpty ? (app.home.host ?? "") : UnreadBadge.stripping(app.title))
                    .font(.system(size: focused ? 12.5 : 10.5, weight: focused ? .semibold : .medium))
                    .foregroundColor(.white.opacity(focused ? 1 : 0.8))
                    .lineLimit(1)
                    .padding(.horizontal, 8)
            }
        }
        .frame(width: size.width, height: size.height)
        .background(Color.black.opacity(focused ? 0.55 : 0.4))
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(focused ? Color.accentColor : Color.white.opacity(0.12),
                               lineWidth: focused ? 2.5 : 0.5)
        )
        .shadow(color: .black.opacity(focused ? 0.5 : 0), radius: focused ? 12 : 0, y: focused ? 4 : 0)
    }
}

private struct SwitcherCard: View {
    let tab: MapTab
    let focused: Bool
    let size: CGSize
    let image: NSImage?
    /// Only here so the card redraws when a new thumbnail is saved.
    let version: Int

    var body: some View {
        // Square tiles that meet their neighbours; the middle one gets rounded corners and a ring.
        let shape = RoundedRectangle(cornerRadius: focused ? TabCard.corner : 0, style: .continuous)
        let titled = size.height >= 46
        ZStack(alignment: .bottomLeading) {
            Color(nsColor: .controlBackgroundColor)
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size.width, height: size.height, alignment: .top)
                    .clipped()
            } else {
                TextureFill(texture: .dots, opacity: 0.12)
                FaviconView(url: tab.url, size: min(36, size.height * 0.4))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if titled {
                // The title on a dark fade along the bottom edge, inside the tile.
                LinearGradient(colors: [.clear, .black.opacity(0.72)], startPoint: .top, endPoint: .bottom)
                    .frame(height: focused ? 40 : 30)
                HStack(spacing: 5) {
                    FaviconView(url: tab.url, size: focused ? 14 : 11)
                    Text(tab.displayTitle)
                        .font(.system(size: focused ? 12.5 : 10, weight: focused ? .semibold : .medium))
                        .foregroundColor(.white.opacity(focused ? 1 : 0.85))
                        .lineLimit(1)
                }
                .padding(.horizontal, focused ? 9 : 6)
                .padding(.bottom, focused ? 7 : 4)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(focused ? Color.accentColor : Color.black.opacity(0.35),
                               lineWidth: focused ? 2.5 : 0.5)
        )
        .shadow(color: .black.opacity(focused ? 0.5 : 0), radius: focused ? 12 : 0, y: focused ? 4 : 0)
    }
}
