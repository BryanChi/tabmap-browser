import AppKit
import SwiftUI
import UniformTypeIdentifiers
import TabMapCore

/// SwiftUI also declares a `TabPlacement`; inside the app, the name means the map's one.
typealias TabPlacement = TabMapCore.TabPlacement

// Dragging tabs around the map.
//
// Every tab cell (chip or card) can be picked up. While it is in the air the map makes room for it
// live: the other tabs slide aside to show where it would land, in its own row or another one, and
// nothing in the map itself changes until it is let go (Esc or a drop outside puts everything back).
//   crossing the middle of a neighbour  → swaps places with it
//   a tab in another row                → slots in on the side of that tab it is over
//   empty space in another row          → joins the end of that row
//   the "New row" strip                 → gets a row of its own
//   the middle of another tab           → handed to `splitHandler` (split view), when `splitAccepts` says yes
//
// This file owns the one drag source and the drop targets, so features that also drag tabs
// plug in through `TabDragState` instead of adding their own onDrag/onDrop to the cells.

/// Where the tab being dragged would go.
enum TabDropTarget: Equatable {
    case before(TabID)
    case after(TabID)
    /// The middle of a tab: "put these two together".
    case onto(TabID)
    case endOfTrail(TrailID)
    case newTrail
}

@MainActor
final class TabDragState: ObservableObject {
    static let shared = TabDragState()

    /// How the other tabs slide aside while one is dragged.
    static let shuffle = Animation.spring(response: 0.28, dampingFraction: 0.86)

    /// The tab in the air, if any.
    @Published private(set) var dragging: TabID?
    /// Where it would land if let go now; the rows draw it there already. Nil: where it started.
    /// Never `.onto`.
    @Published private(set) var slot: TabDropTarget?
    /// Set only to `.onto(tab)` while hovering the middle of a tab split view would accept.
    @Published var target: TabDropTarget?

    /// Set by split view. Called when a tab is dropped on the middle of another tab:
    /// `(dragged, target)`. Return true if the drop was used; false lets it fall back to a move.
    var splitHandler: ((TabID, TabID) -> Bool)?
    /// Set by split view. Asked while hovering: could `dragged` be split with `target`?
    /// The middle of a tab only becomes a drop zone of its own when this says yes,
    /// so the ring never promises a split that would not happen.
    var splitAccepts: ((_ dragged: TabID, _ target: TabID) -> Bool)?

    static let payloadPrefix = "tabmap-tab:"
    static let dropTypes: [UTType] = [.plainText]

    private var monitor: Any?

    private init() {
        // SwiftUI never says when a drag was abandoned (dropped outside, or Esc). Mouse movement
        // and clicks are not delivered while a drag is in the air, so the first one to arrive
        // afterwards means the drag is over.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .leftMouseUp]) { [weak self] event in
            if let self, self.dragging != nil { self.end() }
            return event
        }
    }

    func begin(_ id: TabID) -> NSItemProvider {
        dragging = id
        slot = nil
        target = nil
        return NSItemProvider(object: (Self.payloadPrefix + id.uuidString) as NSString)
    }

    func end() {
        withAnimation(Self.shuffle) {
            if dragging != nil { dragging = nil }
            if slot != nil { slot = nil }
            if target != nil { target = nil }
        }
    }

    /// Moves the tab in the air to a new spot in the map's preview.
    func place(_ newSlot: TabDropTarget?) {
        if case .onto = newSlot { return }
        if target != nil { target = nil }
        guard slot != newSlot else { return }
        withAnimation(Self.shuffle) { slot = newSlot }
    }

    func hoverOnto(_ id: TabID) {
        if target != .onto(id) { target = .onto(id) }
    }

    func leaveOnto(_ id: TabID) {
        if target == .onto(id) { target = nil }
    }

    /// Lets go: the map takes the arrangement the rows have been showing.
    func commit(_ store: BrowserStore) {
        guard let dragged = dragging else { end(); return }
        let placement: TabPlacement?
        switch slot {
        case .before(let t)?: placement = .before(t)
        case .after(let t)?: placement = .after(t)
        case .endOfTrail(let trailID)?:
            // After the row's last open tab, so the newcomer joins the open tabs rather than
            // hiding among closed ones.
            let anchor = store.map.trail(trailID)?.tabs.last { !$0.isClosed && $0.id != dragged }
            placement = anchor.map { .after($0.id) } ?? .endOfTrail(trailID)
        case .newTrail?: placement = .newTrail
        case .onto?, nil: placement = nil
        }
        if let placement { store.moveDragged(dragged, to: placement) }
        end()
    }

    /// True while the preview has the tab in the air somewhere in `trail` (or it has not moved yet
    /// and started there).
    func slotIsIn(_ trail: Trail) -> Bool {
        switch slot {
        case nil: return dragging.map { id in trail.tabs.contains { $0.id == id } } ?? false
        case .before(let t)?, .after(let t)?: return trail.tabs.contains { $0.id == t }
        case .endOfTrail(let id)?: return id == trail.id
        case .newTrail?, .onto?: return false
        }
    }

    /// What a row should draw while a tab is in the air: its tabs with the dragged one moved to
    /// the current slot. `ghost` is set when the dragged tab was a row's only tab and has left it:
    /// the row keeps an invisible stand-in so the map below does not jump up under the pointer.
    struct Preview {
        var leading: [MapTab]
        var closed: [MapTab]
        var ghost: TabID?
    }

    func preview(leading: [MapTab], closed: [MapTab], trailID: TrailID, lookup: (TabID) -> MapTab?) -> Preview {
        guard let id = dragging, let slot else { return Preview(leading: leading, closed: closed) }
        var lead = leading.filter { $0.id != id }
        let shut = closed.filter { $0.id != id }
        let wasHere = lead.count != leading.count || shut.count != closed.count
        var insertAt: Int?
        switch slot {
        case .before(let t): insertAt = lead.firstIndex { $0.id == t }
        case .after(let t): insertAt = lead.firstIndex { $0.id == t }.map { $0 + 1 }
        case .endOfTrail(let t) where t == trailID: insertAt = lead.count
        default: break
        }
        if let i = insertAt, let tab = (leading + closed).first(where: { $0.id == id }) ?? lookup(id) {
            lead.insert(tab, at: i)
            return Preview(leading: lead, closed: shut)
        }
        if wasHere && lead.isEmpty && shut.isEmpty {
            return Preview(leading: leading, closed: closed, ghost: id)
        }
        return Preview(leading: lead, closed: shut)
    }
}

// MARK: Tab cells

private struct TabCellDropDelegate: DropDelegate {
    let tab: MapTab
    let width: CGFloat
    /// Which side of this cell the dragged tab is drawn on in the same row, if it is there.
    let placeholder: HorizontalEdge?
    let drag: TabDragState
    let store: BrowserStore

    private var isSelf: Bool { drag.dragging == tab.id }

    /// Where hovering at this point would put the dragged tab; nil leaves it where it is.
    /// Next to the dragged tab, crossing this cell's middle swaps the two, so a swap never undoes
    /// itself while the pointer stays put. The middle belongs to split view when it is listening.
    private func zone(_ info: DropInfo) -> TabDropTarget? {
        let x = info.location.x
        let w = max(width, 1)
        if x > w * 0.3, x < w * 0.7, drag.splitHandler != nil,
           let dragged = drag.dragging, let accepts = drag.splitAccepts, accepts(dragged, tab.id) {
            return .onto(tab.id)
        }
        switch placeholder {
        case .leading: return x > w * 0.5 ? .after(tab.id) : nil
        case .trailing: return x < w * 0.5 ? .before(tab.id) : nil
        case nil: return x < w / 2 ? .before(tab.id) : .after(tab.id)
        }
    }

    private func update(_ info: DropInfo) {
        guard !isSelf else { drag.leaveOnto(tab.id); return }
        switch zone(info) {
        case .onto(let id)?: drag.hoverOnto(id)
        case let z?: drag.place(z)
        case nil: drag.leaveOnto(tab.id)
        }
    }

    func validateDrop(info: DropInfo) -> Bool { drag.dragging != nil }

    func dropEntered(info: DropInfo) { update(info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard validateDrop(info: info) else { return DropProposal(operation: .forbidden) }
        update(info)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        drag.leaveOnto(tab.id)
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let dragged = drag.dragging else { drag.end(); return false }
        if !isSelf, case .onto? = zone(info), let split = drag.splitHandler, split(dragged, tab.id) {
            drag.end()
            return true
        }
        drag.commit(store)
        return true
    }
}

private struct TabDragDrop: ViewModifier {
    @EnvironmentObject private var store: BrowserStore
    @ObservedObject private var drag = TabDragState.shared
    let tab: MapTab
    let cornerRadius: CGFloat
    /// False for cells that can be picked up but not dropped beside (the trailing closed tabs).
    let acceptsDrops: Bool
    let placeholder: HorizontalEdge?
    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear { width = geo.size.width }
                        .onChange(of: geo.size.width) { width = $0 }
                }
            )
            .opacity(drag.dragging == tab.id ? 0.35 : 1)
            .overlay {
                if drag.target == .onto(tab.id) {
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                }
            }
            .onDrag { drag.begin(tab.id) }
            .modifier(CellDrop(enabled: acceptsDrops,
                               delegate: TabCellDropDelegate(tab: tab, width: width, placeholder: placeholder,
                                                             drag: drag, store: store)))
    }
}

private struct CellDrop: ViewModifier {
    let enabled: Bool
    let delegate: TabCellDropDelegate

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.onDrop(of: TabDragState.dropTypes, delegate: delegate)
        } else {
            content
        }
    }
}

// MARK: Rows

private struct TrailDropDelegate: DropDelegate {
    let trail: Trail
    let drag: TabDragState
    let store: BrowserStore

    /// Arriving from elsewhere, the tab joins the end of the row. Once it is in this row, the gaps
    /// between cells must not throw it to the end, so the row leaves it to the cells.
    private func update() {
        if !drag.slotIsIn(trail) { drag.place(.endOfTrail(trail.id)) }
    }

    func validateDrop(info: DropInfo) -> Bool { drag.dragging != nil }

    func dropEntered(info: DropInfo) { update() }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard validateDrop(info: info) else { return DropProposal(operation: .forbidden) }
        update()
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        guard drag.dragging != nil else { drag.end(); return false }
        drag.commit(store)
        return true
    }
}

private struct TrailDrop: ViewModifier {
    @EnvironmentObject private var store: BrowserStore
    @ObservedObject private var drag = TabDragState.shared
    let trail: Trail
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        content
            .onDrop(of: TabDragState.dropTypes,
                    delegate: TrailDropDelegate(trail: trail, drag: drag, store: store))
    }
}

// MARK: New row

private struct NewTrailDropDelegate: DropDelegate {
    let drag: TabDragState
    let store: BrowserStore

    func validateDrop(info: DropInfo) -> Bool { drag.dragging != nil }
    func dropEntered(info: DropInfo) { drag.place(.newTrail) }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        drag.place(.newTrail)
        return DropProposal(operation: .move)
    }
    func dropExited(info: DropInfo) { if drag.slot == .newTrail { drag.place(nil) } }

    func performDrop(info: DropInfo) -> Bool {
        guard drag.dragging != nil else { drag.end(); return false }
        drag.place(.newTrail)
        drag.commit(store)
        return true
    }
}

/// Floats at the top of the map, where new rows appear, while a tab is in the air. Dropping on it starts a new row.
struct NewTrailDropStrip: View {
    @EnvironmentObject private var store: BrowserStore
    @ObservedObject private var drag = TabDragState.shared
    let style: MapStyle

    var body: some View {
        if drag.dragging != nil {
            let targeted = drag.slot == .newTrail
            HStack(spacing: 6) {
                Image(systemName: "plus.rectangle.on.rectangle")
                Text("New row")
            }
            .font(.system(size: style == .cards ? 13 : 11, weight: .medium))
            .foregroundColor(targeted ? .white : .secondary)
            .frame(maxWidth: .infinity)
            .frame(height: style == .cards ? 56 : 34)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(targeted ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Material.thick))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.secondary.opacity(targeted ? 0 : 0.5),
                                  style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
            )
            .contentShape(Rectangle())
            .onDrop(of: TabDragState.dropTypes, delegate: NewTrailDropDelegate(drag: drag, store: store))
            .padding(style == .cards ? 20 : 8)
        }
    }
}

extension View {
    /// Makes a tab cell draggable, and a place other tabs can be dropped beside.
    /// `placeholder`: which side of this cell the dragged tab is drawn on, when it is in the same row.
    func tabDragDrop(tab: MapTab, cornerRadius: CGFloat = 6, acceptsDrops: Bool = true,
                     placeholder: HorizontalEdge? = nil) -> some View {
        modifier(TabDragDrop(tab: tab, cornerRadius: cornerRadius, acceptsDrops: acceptsDrops,
                             placeholder: placeholder))
    }

    /// Lets tabs be dropped on the empty part of a row, to join it at the end.
    func trailDrop(trail: Trail, cornerRadius: CGFloat) -> some View {
        modifier(TrailDrop(trail: trail, cornerRadius: cornerRadius))
    }
}
