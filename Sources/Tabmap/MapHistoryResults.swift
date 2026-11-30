import SwiftUI
import TabMapCore

/// Pages from your browsing history that match the map overview's search, listed under the
/// matching tabs. Pages already in the map are left out, since their cards show above.
/// ↓ past the map's last row moves into the list, ↑ from its first line goes back to the map,
/// Return opens the highlighted page in a new row. With no tab matching, Return opens the first one.
@MainActor
final class MapHistoryResults: ObservableObject {
    static let shared = MapHistoryResults()
    static let limit = 8

    @Published private(set) var items: [AddressSuggestion] = []
    /// The highlighted line, while the keyboard is in the list rather than the map.
    @Published private(set) var selected: Int?
    /// The card that was picked before ↓ moved into the list, so ↑ can go back to it.
    private var returnTo: TabID?

    private var store: BrowserStore { BrowserStore.shared }

    /// The overview's search text changed.
    func update(query: String) {
        selected = nil
        returnTo = nil
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            if !items.isEmpty { items = [] }
            return
        }
        var inMap = Set<String>()
        for tab in store.map.allTabs {
            if let url = tab.url, let key = VisitIndex.key(url) { inMap.insert(key) }
        }
        let found = AddressSuggester.suggestions(
            for: text, tabs: [], activeTab: nil, bookmarks: [],
            visits: VisitStore.shared.index, now: Date(), limit: Self.limit + 24)
            .filter { VisitIndex.key($0.url).map { !inMap.contains($0) } ?? true }
            .prefix(Self.limit)
        let list = Array(found)
        if list != items { items = list }
    }

    func lastVisit(_ item: AddressSuggestion) -> Date? {
        VisitIndex.key(item.url).flatMap { VisitStore.shared.index.entries[$0]?.last }
    }

    func open(_ item: AddressSuggestion) {
        selected = nil
        if item.url.host != nil { VisitStore.shared.markTyped(item.url) }
        if store.jumpToDuplicates, let existing = store.map.duplicate(of: item.url, from: nil) {
            store.choose(existing)
            return
        }
        store.newTabFromMap(inRow: nil, url: item.url)
    }

    /// Keys in the overview. `rows` gives the map's rows as the arrows walk them.
    /// Returns true when the key was used here.
    func handleOverviewKey(_ event: NSEvent, rows: () -> [[TabID]]) -> Bool {
        guard !items.isEmpty else { return false }
        let plain = event.modifierFlags.intersection([.command, .option, .control]).isEmpty
        guard plain else { return false }
        switch event.keyCode {
        case 125: // down
            if let i = selected {
                selected = min(i + 1, items.count - 1)
                return true
            }
            let current = store.overviewSelection
            let map = rows()
            let next = GridNav.move(from: current, .down, in: map)
            // Still room to go down in the map: let it move there.
            if next != nil, next != current { return false }
            returnTo = current
            store.overviewSelection = nil
            selected = 0
            return true
        case 126: // up
            guard let i = selected else { return false }
            if i > 0 {
                selected = i - 1
            } else {
                selected = nil
                store.overviewSelection = returnTo ?? rows().last?.first
            }
            return true
        case 36, 76: // return, enter
            if let i = selected, items.indices.contains(i) {
                open(items[i])
                return true
            }
            // Nothing in the map matches: Return opens the best page from history.
            if store.overviewSelection == nil, rows().isEmpty {
                open(items[0])
                return true
            }
            return false
        default:
            return false
        }
    }
}

/// Drawn under the map in the overview while searching.
struct MapHistoryResultsList: View {
    @ObservedObject private var model = MapHistoryResults.shared

    var body: some View {
        if !model.items.isEmpty {
            ScrollViewReader { proxy in
                VStack(alignment: .leading, spacing: 6) {
                    Label("From your history", systemImage: "clock.arrow.circlepath")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)
                        .padding(.leading, 6)
                    VStack(spacing: 1) {
                        ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
                            MapHistoryRow(item: item,
                                          when: model.lastVisit(item),
                                          highlighted: model.selected == index) { model.open(item) }
                                .id("map-history-\(index)")
                        }
                    }
                    .padding(5)
                    .mapGlass(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .frame(maxWidth: 720, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onChange(of: model.selected) { i in
                    guard let i else { return }
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("map-history-\(i)") }
                }
            }
        }
    }
}

private struct MapHistoryRow: View {
    let item: AddressSuggestion
    let when: Date?
    let highlighted: Bool
    let action: () -> Void
    @State private var hovered = false

    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f
    }()

    var body: some View {
        HStack(spacing: 10) {
            FaviconView(url: item.url, size: 16)
            Text(item.title)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            Text(AddressSuggester.plainAddress(item.url))
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 6)
            if let when {
                Text(Self.relative.localizedString(for: when, relativeTo: Date()))
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(highlighted ? Color.accentColor.opacity(0.28) : Color.primary.opacity(hovered ? 0.07 : 0)))
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
        .onHover { hovered = $0 }
        .help("Open in a new row")
    }
}
