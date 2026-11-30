import SwiftUI
import AppKit
import TabMapCore

/// Dock-style dragging for the search switch bar's site chips.
///
/// Drag a chip sideways and the others slide aside to make room; let go and it drops into the gap.
/// Drag it well above or below the bar and it shows "Remove" with the disappearing-item cursor;
/// let go there and it vanishes in a puff of smoke, like a Dock icon. A plain click is untouched:
/// the drag only starts after the pointer moves a few points.
///
/// While dragging, the chip itself is drawn in a small borderless panel that follows the pointer,
/// so it can leave the 34 pt bar (and the window) without being clipped. Its slot in the bar
/// stays as an invisible gap.
@MainActor
final class SearchSwitchDrag: ObservableObject {
    static let space = "searchSwitchStrip"
    /// How far from the bar's middle (vertically) the pointer has to go for a drop to remove the site.
    static let removeDistance: CGFloat = 62
    private static let spacing: CGFloat = 4
    private static let slide = Animation.spring(response: 0.3, dampingFraction: 0.82)

    /// True while a chip is being dragged and briefly after, so the button under the pointer
    /// does not also take the mouse-up as a click.
    static private(set) var suppressesClick = false

    @Published private(set) var draggingID: String?
    @Published private(set) var removing = false
    /// Where the dragged chip would land among the bar's movable chips; nil while removing.
    @Published private(set) var target: Int?

    /// Chip frames in the strip's coordinate space, as laid out (offsets not included).
    var frames: [String: CGRect] = [:]
    /// The movable chips' ids, in bar order (the search engine's own chip is fixed in front).
    var order: [String] = []
    var stripHeight: CGFloat = SearchSwitchBar.height

    private var from = 0
    private var grab: CGPoint = .zero
    private var location: CGPoint = .zero
    private var panel: NSPanel?
    private var preview: PreviewModel?
    private var cursorPushed = false

    // MARK: Layout while dragging

    /// How far a chip slides to make room for (or close up behind) the dragged one.
    func offset(for id: String) -> CGFloat {
        guard let dragging = draggingID, id != dragging,
              let i = order.firstIndex(of: id), let width = frames[dragging]?.width else { return 0 }
        let w = width + Self.spacing
        guard let to = target else { return i > from ? -w : 0 }
        if from < i && i <= to { return -w }
        if to <= i && i < from { return w }
        return 0
    }

    // MARK: Gesture

    func changed(_ id: String, _ value: DragGesture.Value, preview label: AnyView) {
        if draggingID == nil {
            guard let frame = frames[id], let index = order.firstIndex(of: id) else { return }
            begin(id, index: index, frame: frame, start: value.startLocation, label: label)
        }
        guard draggingID == id else { return }
        location = value.location
        movePanel()
        let nowRemoving = abs(value.location.y - stripHeight / 2) > Self.removeDistance
        let nowTarget = nowRemoving ? nil : insertionIndex(id)
        if nowRemoving != removing || nowTarget != target {
            withAnimation(Self.slide) {
                removing = nowRemoving
                target = nowTarget
            }
            preview?.removing = nowRemoving
            setRemoveCursor(nowRemoving)
        }
    }

    func ended(_ id: String, move: @escaping (_ id: String, _ newOrder: [String]) -> Void,
               remove: @escaping (_ id: String) -> Void) {
        guard draggingID == id else { return }
        setRemoveCursor(false)
        if removing {
            poof()
            withAnimation(Self.slide) {
                remove(id)
                finish()
            }
            return
        }
        let to = target ?? from
        var newOrder = order
        newOrder.remove(at: from)
        newOrder.insert(id, at: min(to, newOrder.count))
        settlePanel(into: slotX(id, to: to)) { [weak self] in
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                if to != self?.from { move(id, newOrder) }
                self?.finish()
            }
        }
    }

    // MARK: Private

    private func begin(_ id: String, index: Int, frame: CGRect, start: CGPoint, label: AnyView) {
        Self.suppressesClick = true
        from = index
        grab = CGPoint(x: start.x - frame.minX, y: start.y - frame.minY)
        location = start
        draggingID = id
        target = index
        removing = false
        openPanel(size: frame.size, label: label)
    }

    /// Where the dragged chip's middle sits among the other chips' (laid-out) middles.
    private func insertionIndex(_ id: String) -> Int {
        guard let frame = frames[id] else { return from }
        let middle = location.x - grab.x + frame.width / 2
        return order.filter { $0 != id }.filter { (frames[$0]?.midX ?? .infinity) < middle }.count
    }

    /// The left edge (strip space) of the gap the chip drops into.
    private func slotX(_ id: String, to: Int) -> CGFloat {
        guard let frame = frames[id] else { return 0 }
        if to > from, let neighbour = frames[order[to]] { return neighbour.maxX - frame.width }
        if to < from, let neighbour = frames[order[to]] { return neighbour.minX }
        return frame.minX
    }

    private func finish() {
        draggingID = nil
        target = nil
        removing = false
        frames = [:]
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            if self.draggingID == nil { Self.suppressesClick = false }
        }
    }

    private func setRemoveCursor(_ on: Bool) {
        if on && !cursorPushed {
            NSCursor.disappearingItem.push()
            cursorPushed = true
        } else if !on && cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
    }

    // MARK: Floating chip

    /// Room around the chip inside the panel for its lift (scale and shadow) and the "Remove" label.
    private static let margin = CGSize(width: 16, height: 14)
    private static let labelRoom: CGFloat = 22

    final class PreviewModel: ObservableObject {
        @Published var lifted = false
        @Published var removing = false
        @Published var vanishing = false
    }

    private func openPanel(size: CGSize, label: AnyView) {
        let model = PreviewModel()
        preview = model
        let full = NSSize(width: size.width + Self.margin.width * 2,
                          height: size.height + Self.margin.height * 2 + Self.labelRoom)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: full),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .popUpMenu
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary, .canJoinAllSpaces]
        let host = NSHostingView(rootView: DragPreview(model: model, label: label, chipSize: size,
                                                       margin: Self.margin, labelRoom: Self.labelRoom))
        host.frame = NSRect(origin: .zero, size: full)
        panel.contentView = host
        self.panel = panel
        movePanel()
        panel.orderFrontRegardless()
        DispatchQueue.main.async { model.lifted = true }
    }

    /// The panel's origin (screen space) that puts the chip under the pointer where it was grabbed.
    private func panelOrigin(mouse: NSPoint) -> NSPoint {
        guard let panel else { return .zero }
        let chipHeight = panel.frame.height - Self.margin.height * 2 - Self.labelRoom
        // Screen y grows upwards; the chip's top sits `margin.height` below the panel's top.
        let chipBottom = mouse.y - (chipHeight - grab.y)
        return NSPoint(x: mouse.x - grab.x - Self.margin.width,
                       y: chipBottom - Self.margin.height - Self.labelRoom)
    }

    private func movePanel() {
        panel?.setFrameOrigin(panelOrigin(mouse: NSEvent.mouseLocation))
    }

    /// Glides the floating chip into its slot in the bar, then closes it.
    private func settlePanel(into slotX: CGFloat, done: @escaping () -> Void) {
        guard let panel, let frames = draggingID.flatMap({ frames[$0] }) else {
            closePanel(); done(); return
        }
        // Where the chip is now (strip space) versus where it goes.
        let nowX = location.x - grab.x, nowY = location.y - grab.y
        let dx = slotX - nowX, dy = frames.minY - nowY
        var end = panel.frame
        end.origin.x += dx
        end.origin.y -= dy
        preview?.lifted = false
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(end, display: true)
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                self?.closePanel()
                done()
            }
        })
    }

    /// The Dock's puff of smoke where the chip was let go, as the chip itself bursts and fades.
    private func poof() {
        let point = NSEvent.mouseLocation
        NSAnimationEffect.poof.show(centeredAt: point, size: NSSize(width: 48, height: 48))
        preview?.vanishing = true
        let panel = self.panel
        self.panel = nil
        preview = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { panel?.orderOut(nil); panel?.close() }
    }

    private func closePanel() {
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        preview = nil
    }
}

/// The chip as it floats under the pointer: lifted a little, with a soft shadow; faded with a
/// "Remove" tag while it is far enough from the bar to be removed.
private struct DragPreview: View {
    @ObservedObject var model: SearchSwitchDrag.PreviewModel
    let label: AnyView
    let chipSize: CGSize
    let margin: CGSize
    let labelRoom: CGFloat

    var body: some View {
        VStack(spacing: 4) {
            label
                .frame(width: chipSize.width, height: chipSize.height)
                .background(
                    Capsule().fill(Color(nsColor: .windowBackgroundColor).opacity(0.92))
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
                )
                .shadow(color: .black.opacity(model.lifted ? 0.25 : 0.08), radius: model.lifted ? 7 : 2,
                        y: model.lifted ? 3 : 1)
                .scaleEffect(model.vanishing ? 1.5 : (model.lifted ? 1.08 : 1))
                .opacity(model.vanishing ? 0 : (model.removing ? 0.6 : 1))
                .blur(radius: model.vanishing ? 6 : 0)
            Text("Remove")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .frame(height: 17)
                .background(Capsule().fill(Color.black.opacity(0.62)))
                .opacity(model.removing && !model.vanishing ? 1 : 0)
                .scaleEffect(model.removing ? 1 : 0.85, anchor: .top)
        }
        .padding(.horizontal, margin.width)
        .padding(.top, margin.height)
        .frame(width: chipSize.width + margin.width * 2,
               height: chipSize.height + margin.height * 2 + labelRoom, alignment: .top)
        .animation(.spring(response: 0.22, dampingFraction: 0.8), value: model.lifted)
        .animation(.spring(response: 0.22, dampingFraction: 0.8), value: model.removing)
        .animation(.easeOut(duration: 0.22), value: model.vanishing)
    }
}

/// Collects the chips' laid-out frames in the strip.
private struct ChipFrames: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

extension View {
    /// Makes a bar chip draggable: sideways to reorder, far off the bar to remove.
    /// `preview` is how the chip looks while it floats under the pointer.
    func searchSwitchDraggable<Preview: View>(_ id: String, drag: SearchSwitchDrag, enabled: Bool,
                                              @ViewBuilder preview: @escaping () -> Preview) -> some View {
        modifier(SearchSwitchDraggable(id: id, drag: drag, enabled: enabled, preview: { AnyView(preview()) }))
    }

    /// Put on the strip's row of chips: the coordinate space the chips measure and drag in.
    func searchSwitchDragSpace(_ drag: SearchSwitchDrag, order: [String]) -> some View {
        coordinateSpace(name: SearchSwitchDrag.space)
            .onPreferenceChange(ChipFrames.self) { frames in
                if drag.draggingID == nil { drag.frames = frames }
            }
            .onAppear { drag.order = order }
            .onChange(of: order) { order in
                if drag.draggingID == nil { drag.order = order }
            }
    }
}

private struct SearchSwitchDraggable: ViewModifier {
    @EnvironmentObject private var favicons: FaviconStore
    let id: String
    @ObservedObject var drag: SearchSwitchDrag
    let enabled: Bool
    let preview: () -> AnyView

    func body(content: Content) -> some View {
        content
            .background(GeometryReader { geometry in
                Color.clear.preference(key: ChipFrames.self,
                                       value: [id: geometry.frame(in: .named(SearchSwitchDrag.space))])
            })
            .opacity(drag.draggingID == id ? 0 : 1)
            .offset(x: drag.offset(for: id))
            .simultaneousGesture(
                DragGesture(minimumDistance: 5, coordinateSpace: .named(SearchSwitchDrag.space))
                    .onChanged { value in
                        drag.changed(id, value, preview: AnyView(preview().environmentObject(favicons)))
                    }
                    .onEnded { _ in
                        drag.ended(id, move: { id, order in SearchSwitchSites.shared.reorder(id, newOrder: order) },
                                   remove: { SearchSwitchSites.shared.setHidden($0, true) })
                    },
                including: enabled ? .all : .subviews
            )
    }
}

extension SearchSwitchSites {
    /// Puts `id` where it now sits in `newOrder` (the bar's movable chips after the drag), keeping
    /// hidden sites where they were in the full list.
    func reorder(_ id: String, newOrder: [String]) {
        guard let at = newOrder.firstIndex(of: id), let moving = sites.first(where: { $0.id == id }) else { return }
        var list = sites
        list.removeAll { $0.id == id }
        if at + 1 < newOrder.count, let next = list.firstIndex(where: { $0.id == newOrder[at + 1] }) {
            list.insert(moving, at: next)
        } else if at > 0, let previous = list.firstIndex(where: { $0.id == newOrder[at - 1] }) {
            list.insert(moving, at: previous + 1)
        } else {
            list.insert(moving, at: 0)
        }
        sites = list
    }
}
