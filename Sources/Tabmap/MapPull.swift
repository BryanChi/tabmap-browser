import AppKit
import SwiftUI
import TabMapCore

// ⌥-scroll in the tab map makes new tabs:
//   scroll right over a row, past its last tab: a ghost card fills in at the row's end, and becomes
//   a new tab in that row
//   scroll up anywhere in the map: a ghost row fills in at the top, and becomes a new tab in a new row
// The ghost commits once it is full: on lifting the fingers (trackpad), or on the notch that fills it
// (mouse wheel). Lifting early, or scrolling back, lets it go.

@MainActor
final class MapPull: ObservableObject {
    static let shared = MapPull()

    enum Target: Equatable {
        case tab(TrailID, MapStyle)
        case lane(MapStyle)
    }

    /// What the ghost is growing into, and how full it is (0...1, a little past 1 while overpulled).
    @Published private(set) var target: Target?
    @Published private(set) var progress: CGFloat = 0

    /// Where the maps and their rows were last laid out, in window coordinates from the top left.
    private var mapFrames: [MapStyle: CGRect] = [:]
    private var rowFrames: [RowKey: CGRect] = [:]

    private struct RowKey: Hashable {
        let trail: TrailID
        let style: MapStyle
    }

    private var installed = false
    private var travel: CGFloat = 0
    private var gestureActive = false
    private var swallowMomentum = false
    private var lastWheel = Date.distantPast
    private var wheelReset: Task<Void, Never>?
    private var armedFeedback = false

    private var store: BrowserStore { BrowserStore.shared }

    func install() {
        guard !installed else { return }
        installed = true
        NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            MapPull.shared.handle(event)
        }
    }

    // MARK: Layout reports

    func setMapFrame(_ frame: CGRect?, style: MapStyle) {
        mapFrames[style] = frame
    }

    func setRowFrame(_ frame: CGRect?, trail: TrailID, style: MapStyle) {
        rowFrames[RowKey(trail: trail, style: style)] = frame
    }

    // MARK: Scrolling

    /// How far to pull for the ghost to fill: a card's width for a tab, a short row's height for a lane.
    private func distance(for target: Target) -> CGFloat {
        switch target {
        case .tab(_, .cards): return TabCardMetrics.width * 0.8
        case .tab(_, .chips): return 110
        case .lane(.cards): return 120
        case .lane(.chips): return 70
        }
    }

    /// The map the pointer is in: the overview when it is up, otherwise the sidebar.
    private func mapUnderPointer(_ event: NSEvent) -> (MapStyle, CGPoint)? {
        guard let window = store.window, event.window === window, let content = window.contentView,
              !BookmarkStore.shared.boardShown, !AppDock.shared.isFront else { return nil }
        let p = event.locationInWindow
        let point = CGPoint(x: p.x, y: content.bounds.height - p.y)
        let style: MapStyle = store.overviewShown ? .cards : .chips
        if style == .chips, !(store.sidebarShown || store.sidebarPeek) { return nil }
        guard let frame = mapFrames[style], frame.contains(point) else { return nil }
        return (style, point)
    }

    private func rowUnder(_ point: CGPoint, style: MapStyle) -> TrailID? {
        rowFrames.first { key, frame in key.style == style && frame.contains(point) }?.key.trail
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        if HoldSwitcher.shared.owns(event) { return nil }  // two fingers move the ⌥ switcher's camera
        if AIPanel.shared.claims(event) { return event }  // scrolling the AI panel
        // The coast after a pull belongs to the pull, not to the map's scroll views.
        if !event.momentumPhase.isEmpty { return swallowMomentum ? nil : event }

        let began = event.phase.contains(.began) || event.phase.contains(.mayBegin)
        let ended = event.phase.contains(.ended) || event.phase.contains(.cancelled)

        if began {
            swallowMomentum = false
            gestureActive = false
            guard event.modifierFlags.contains(.option), mapUnderPointer(event) != nil else { return event }
            gestureActive = true
            travel = 0
            return nil
        }

        if event.phase.isEmpty {
            return handleWheel(event)
        }

        guard gestureActive else { return event }
        if ended {
            gestureActive = false
            swallowMomentum = true
            finish()
            return nil
        }

        guard let hit = mapUnderPointer(event) ?? lastPoint else { return nil }
        lastPoint = hit
        let (style, point) = hit
        pull(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY, style: style, point: point)
        return nil
    }

    private var lastPoint: (MapStyle, CGPoint)?

    /// Adds one step of scrolling to the pull, picking what it pulls on the first clear step.
    private func pull(dx: CGFloat, dy: CGFloat, style: MapStyle, point: CGPoint) {
        if target == nil {
            // Scrolling right shows what is past the right end: negative x. Scrolling up: positive y.
            if -dx > abs(dy), -dx > 1, let trail = rowUnder(point, style: style) {
                start(.tab(trail, style))
            } else if dy > abs(dx), dy > 1 {
                start(.lane(style))
            } else {
                return
            }
        }
        guard let target else { return }
        switch target {
        case .tab: travel += -dx
        case .lane: travel += dy
        }
        travel = max(0, travel)
        setProgress(travel / distance(for: target))
        if travel == 0 { cancel() }
    }

    private func start(_ target: Target) {
        travel = 0
        armedFeedback = false
        withAnimation(.easeOut(duration: 0.12)) { self.target = target }
    }

    private func setProgress(_ value: CGFloat) {
        // Past full, it gives a little more with each step, like a rubber band.
        let shown = value <= 1 ? value : 1 + (1 - 1 / (1 + (value - 1) * 0.6)) * 0.25
        progress = shown
        let full = value >= 1
        if full != armedFeedback {
            armedFeedback = full
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }

    private func finish() {
        guard let target else { return }
        if progress >= 1 { commit(target) } else { cancel() }
    }

    private func cancel() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            target = nil
            progress = 0
        }
        travel = 0
        lastPoint = nil
    }

    private func commit(_ target: Target) {
        // The ghost goes away as the real card slides into its place.
        withAnimation(.easeOut(duration: 0.15)) {
            self.target = nil
            progress = 0
        }
        travel = 0
        lastPoint = nil
        switch target {
        case .tab(let trail, _): store.newTabFromMap(inRow: trail)
        case .lane: store.newTabFromMap(inRow: nil)
        }
    }

    /// A plain mouse wheel has no phases: each ⌥-notch fills a third of the ghost, and the one that
    /// fills it commits. Left alone for a moment, a part-filled ghost lets go.
    private func handleWheel(_ event: NSEvent) -> NSEvent? {
        guard event.modifierFlags.contains(.option), let (style, point) = mapUnderPointer(event) else { return event }
        let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
        let now = Date()
        // One step per notch, however many lines the system turns a notch into.
        if now.timeIntervalSince(lastWheel) > 0.08, max(abs(dx), abs(dy)) > 0 {
            lastWheel = now
            if target == nil {
                // ⌥-wheel up: a new row. ⌥-wheel down, or tilted right, over a row: a tab at its end.
                if dx < 0 || (dx == 0 && dy < 0), let trail = rowUnder(point, style: style) {
                    start(.tab(trail, style))
                } else if dy > 0 {
                    start(.lane(style))
                }
            }
            if let target {
                let full = distance(for: target)
                travel += full / 3 + 1
                setProgress(travel / full)
                if travel >= full { commit(target) }
            }
        }
        wheelReset?.cancel()
        wheelReset = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled, let self, self.target != nil else { return }
            self.cancel()
        }
        return nil
    }
}

// MARK: Views

/// The dashed outline a pull grows: a card (or chip) at a row's end, or a row at the top of the map.
struct PullGhost: View {
    let style: MapStyle
    let lane: Bool
    let progress: CGFloat

    var body: some View {
        let p = min(1, max(0, progress))
        let full = progress >= 1
        let size = Self.size(style: style, lane: lane)
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: corner)
                .fill(Color.accentColor.opacity(full ? 0.22 : 0.06))
            // Fills left to right as the pull goes on.
            RoundedRectangle(cornerRadius: corner)
                .fill(Color.accentColor.opacity(0.16))
                .frame(width: size.width * p)
            RoundedRectangle(cornerRadius: corner)
                .strokeBorder(Color.accentColor.opacity(full ? 0.9 : 0.5),
                              style: StrokeStyle(lineWidth: full ? 2 : 1, dash: full ? [] : [5, 4]))
            HStack(spacing: 6) {
                Image(systemName: full ? "plus.circle.fill" : "plus")
                Text(full ? (lane ? "Let go for a new row" : "Let go for a new tab")
                          : (lane ? "New row" : "New tab"))
                    .lineLimit(1)
            }
            .font(.system(size: style == .cards ? 12 : 10, weight: .medium))
            .foregroundColor(.accentColor.opacity(0.4 + 0.6 * p))
            .frame(width: size.width)
        }
        .frame(width: size.width * (lane ? 1 : max(0.2, p)) * (progress > 1 ? progress : 1),
               height: lane ? size.height * max(0.15, p) : size.height)
        .clipped()
        .opacity(0.35 + 0.65 * p)
        .allowsHitTesting(false)
    }

    private var corner: CGFloat { style == .cards ? 8 : 6 }

    static func size(style: MapStyle, lane: Bool) -> CGSize {
        switch (style, lane) {
        case (.cards, false): return CGSize(width: TabCardMetrics.width, height: TabCardMetrics.height)
        case (.chips, false): return CGSize(width: 110, height: 26)
        case (.cards, true): return CGSize(width: TabCardMetrics.width, height: TabCardMetrics.height + 16)
        case (.chips, true): return CGSize(width: 150, height: 34)
        }
    }
}

extension View {
    /// Tells `MapPull` where this map is, so ⌥-scroll over it pulls ghosts instead of scrolling.
    func reportsPullMapFrame(_ style: MapStyle) -> some View {
        background(GeometryReader { geometry in
            Color.clear
                .onAppear { MapPull.shared.setMapFrame(geometry.frame(in: .global), style: style) }
                .onChange(of: geometry.frame(in: .global)) { MapPull.shared.setMapFrame($0, style: style) }
                .onDisappear { MapPull.shared.setMapFrame(nil, style: style) }
        })
    }

    /// Tells `MapPull` where this row is, so ⌥-scroll right over it grows a ghost tab at its end.
    func reportsPullRowFrame(_ trail: TrailID, style: MapStyle) -> some View {
        background(GeometryReader { geometry in
            Color.clear
                .onAppear { MapPull.shared.setRowFrame(geometry.frame(in: .global), trail: trail, style: style) }
                .onChange(of: geometry.frame(in: .global)) { MapPull.shared.setRowFrame($0, trail: trail, style: style) }
                .onDisappear { MapPull.shared.setRowFrame(nil, trail: trail, style: style) }
        })
    }
}

extension MapPull {
    static let tabGhostID = "map-pull-tab-ghost"
    static let laneGhostID = "map-pull-lane-ghost"
}

/// Reports a live row's frame to `MapPull`; archived (closed) rows take no new tabs.
struct PullRowReport: ViewModifier {
    let trail: TrailID
    let style: MapStyle
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled { content.reportsPullRowFrame(trail, style: style) } else { content }
    }
}

/// Scrolls the map to its top when a row-to-be starts to fill in there.
struct PullLaneReveal: ViewModifier {
    @ObservedObject private var pull = MapPull.shared
    let style: MapStyle
    let proxy: ScrollViewProxy

    func body(content: Content) -> some View {
        content.onChange(of: pull.target == .lane(style)) { pulling in
            guard pulling else { return }
            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(MapPull.laneGhostID, anchor: .top) }
        }
    }
}

/// The empty place past a row's last open tab. Faint while the pointer is on the row, outlined
/// under the pointer; a click opens a new tab there.
struct EmptyTabSlot: View {
    let style: MapStyle
    let rowHovered: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        let size = PullGhost.size(style: style, lane: false)
        let corner: CGFloat = style == .cards ? 8 : 6
        ZStack {
            RoundedRectangle(cornerRadius: corner)
                .fill(Color.primary.opacity(hovered ? 0.06 : 0.001)) // near-clear still takes clicks
            RoundedRectangle(cornerRadius: corner)
                .strokeBorder(Color.secondary.opacity(hovered ? 0.6 : 0.25),
                              style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                .opacity(hovered || rowHovered ? 1 : 0)
            Image(systemName: "plus")
                .font(.system(size: style == .cards ? 18 : 10, weight: .medium))
                .foregroundColor(.secondary)
                .opacity(hovered ? 1 : (rowHovered ? 0.5 : 0))
        }
        .frame(width: style == .cards ? size.width : 34, height: size.height)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onTapGesture(perform: action)
        .help("New tab in this row (or ⌥-scroll right)")
        .animation(.easeOut(duration: 0.12), value: hovered)
        .animation(.easeOut(duration: 0.12), value: rowHovered)
    }
}
