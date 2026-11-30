import Combine
import SwiftUI
import TabMapCore

// The closed-rows history, drawn at the bottom of the map (both sizes): every row the closed section
// no longer shows, as hatched, dimmer lanes under day headings. Clicking a card brings its whole row
// back and opens that page. Reached by scrolling, from the History control on the Closed line, or with
// View → Show History (⌘Y). Lanes are built as they scroll in and draw site icons only: no web views,
// no thumbnails. Not shown while the map is being searched.

@MainActor
final class MapHistory {
    static let shared = MapHistory()
    /// Asks the map of this size to scroll to its history.
    let reveal = PassthroughSubject<MapStyle, Never>()

    static func anchor(_ style: MapStyle) -> String { style == .cards ? "map-history-cards" : "map-history-chips" }

    /// Show History: opens the map if it is not up, then scrolls down to the history.
    func show() {
        let store = BrowserStore.shared
        guard !store.overviewShown else {
            store.overviewQuery = ""
            DispatchQueue.main.async { self.reveal.send(.cards) }
            return
        }
        store.toggleOverview()
        Task { @MainActor in
            // After the map has opened and scrolled to the current tab.
            try? await Task.sleep(nanoseconds: 450_000_000)
            self.reveal.send(.cards)
        }
    }
}

struct MapHistorySection: View {
    let days: [HistoryDay]
    let style: MapStyle
    let now: Date
    let lane: (Trail) -> AnyView

    var body: some View {
        LazyVStack(alignment: .leading, spacing: style == .cards ? 14 : 7) {
            ForEach(days) { day in
                Text(day.label(now: now))
                    .font(.system(size: style == .cards ? 12 : 11, weight: .semibold))
                    .foregroundColor(.secondary)
                    .padding(.leading, style == .cards ? 6 : 4)
                    .padding(.top, style == .cards ? 8 : 4)
                ForEach(day.rows) { lane($0) }
            }
        }
    }
}

/// The quiet "History" control on the map's Closed line.
struct MapHistoryButton: View {
    let style: MapStyle
    @State private var hovered = false

    var body: some View {
        Button { MapHistory.shared.reveal.send(style) } label: {
            HStack(spacing: 3) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: style == .cards ? 9 : 8, weight: .semibold))
                Text("HISTORY")
                    .font(.system(size: style == .cards ? 10 : 9, weight: .semibold))
                    .tracking(0.9)
            }
            .foregroundColor(.secondary.opacity(hovered ? 0.9 : 0.5))
            .contentShape(Rectangle())
            .fixedSize()
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("Go down to History (⌘Y). Right-click to delete it.")
        .contextMenu {
            Button("Show History") { MapHistory.shared.reveal.send(style) }
            Divider()
            Button("Delete All History…") { RowControls.shared.confirmDeleteHistory() }
        }
    }
}

/// Scrolls a map down to its history when asked.
struct MapHistoryScroll: ViewModifier {
    let style: MapStyle
    let proxy: ScrollViewProxy

    func body(content: Content) -> some View {
        content.onReceive(MapHistory.shared.reveal) { target in
            guard target == style else { return }
            withAnimation(.spring(response: 0.5, dampingFraction: 0.9)) {
                proxy.scrollTo(MapHistory.anchor(style), anchor: UnitPoint(x: 0.5, y: style == .cards ? 0.15 : 0.02))
            }
        }
    }
}
