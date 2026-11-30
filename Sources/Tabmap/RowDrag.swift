import SwiftUI
import TabMapCore

// Dragging a whole row up or down the map, for the "Manual" row order.
// A live row is picked up by its name line or by the grip among its hover buttons (RowButtons);
// tabs keep their own drag (TabDrag.swift). While dragging, the row follows the pointer; on release
// it lands between the rows it was dropped between (`TabMap.moveRow`). Dragging a row while another
// order is chosen first switches the map to Manual, ranking every row where it is on screen, so only
// the dragged row moves.
//
// Hooks: RowFrame applies `.rowDragTarget(trail:style:archived:)`; its name line and RowButtons'
// grip get `.rowDragHandle(trail:style:)`.

@MainActor
final class RowDrag: ObservableObject {
    static let shared = RowDrag()

    /// The row being dragged, and in which map (sidebar or overview).
    @Published private(set) var dragging: TrailID?
    @Published private(set) var draggingStyle: MapStyle?
    @Published private(set) var offset: CGFloat = 0
    /// Live rows' frames in global coordinates, per map.
    fileprivate var frames: [MapStyle: [TrailID: CGRect]] = [:]

    fileprivate func changed(_ id: TrailID, style: MapStyle, translation: CGFloat) {
        if dragging != id {
            dragging = id
            draggingStyle = style
        }
        offset = translation
    }

    fileprivate func ended(_ id: TrailID, style: MapStyle, translation: CGFloat) {
        defer {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.86)) {
                dragging = nil
                draggingStyle = nil
                offset = 0
            }
        }
        guard let mine = frames[style]?[id], abs(translation) > 4 else { return }
        let store = BrowserStore.shared
        // The other live rows on screen in this map, top to bottom.
        let others = (frames[style] ?? [:])
            .filter { $0.key != id && store.map.trail($0.key)?.hasOpenTabs == true }
            .sorted { $0.value.minY < $1.value.minY }
        let dropY = mine.midY + translation
        let index = others.firstIndex { dropY < $0.value.midY } ?? others.count
        let above = index > 0 ? others[index - 1].key : nil
        let below = index < others.count ? others[index].key : nil
        // Dropped where it already was: nothing to do.
        let currentIndex = others.firstIndex { mine.midY < $0.value.midY } ?? others.count
        if currentIndex == index, store.map.settings.rowOrder == .manual { return }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.86)) {
            store.editMap { map in
                if map.settings.rowOrder != .manual {
                    map.seedManualRanks(from: map.settings.rowOrder)
                    map.settings.rowOrder = .manual
                }
                map.moveRow(id, above: above, below: below)
                return true
            }
        }
    }

    fileprivate func report(_ id: TrailID, style: MapStyle, frame: CGRect?) {
        frames[style, default: [:]][id] = frame
    }
}

private struct RowDragTarget: ViewModifier {
    @ObservedObject private var drag = RowDrag.shared
    let trail: TrailID
    let style: MapStyle
    let archived: Bool

    func body(content: Content) -> some View {
        let lifted = drag.dragging == trail && drag.draggingStyle == style
        content
            .background {
                if !archived {
                    GeometryReader { proxy in
                        let frame = proxy.frame(in: .global)
                        Color.clear
                            .onAppear { drag.report(trail, style: style, frame: frame) }
                            .onChange(of: frame) { drag.report(trail, style: style, frame: $0) }
                            .onDisappear { drag.report(trail, style: style, frame: nil) }
                    }
                }
            }
            .offset(y: lifted ? drag.offset : 0)
            .shadow(color: .black.opacity(lifted ? 0.18 : 0), radius: lifted ? 12 : 0, y: lifted ? 4 : 0)
            .zIndex(lifted ? 1 : 0)
    }
}

private struct RowDragHandle: ViewModifier {
    let trail: TrailID
    let style: MapStyle
    let enabled: Bool

    func body(content: Content) -> some View {
        content.gesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .global)
                .onChanged { RowDrag.shared.changed(trail, style: style, translation: $0.translation.height) }
                .onEnded { RowDrag.shared.ended(trail, style: style, translation: $0.translation.height) },
            including: enabled ? .all : .subviews
        )
    }
}

extension View {
    /// Lets the row follow the pointer while it is dragged, and records where it is.
    func rowDragTarget(trail: TrailID, style: MapStyle, archived: Bool) -> some View {
        modifier(RowDragTarget(trail: trail, style: style, archived: archived))
    }

    /// Dragging this view up or down moves its row (switching the map to the Manual order).
    func rowDragHandle(trail: TrailID, style: MapStyle, enabled: Bool = true) -> some View {
        modifier(RowDragHandle(trail: trail, style: style, enabled: enabled))
    }
}
