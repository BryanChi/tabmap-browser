import SwiftUI
import TabMapCore

/// The list that drops down under the address field while you type: open tabs, bookmarks and pages
/// you have been to whose title or address has what you typed anywhere in it.
/// ↑/↓ pick a line, Return opens it, Esc closes it, a click opens one.
@MainActor
final class AddressSuggestions: ObservableObject {
    static let shared = AddressSuggestions()

    @Published private(set) var items: [AddressSuggestion] = []
    /// The highlighted line, or nil when Return should go to what is typed.
    @Published private(set) var selected: Int?

    private var store: BrowserStore { BrowserStore.shared }

    /// The field's text changed by typing (before any inline completion).
    func typed(_ text: String) {
        let found = AddressSuggester.suggestions(
            for: text,
            tabs: store.map.allTabs,
            activeTab: store.map.activeTabID,
            bookmarks: BookmarkStore.shared.library.bookmarks,
            visits: VisitStore.shared.index,
            now: Date())
        if found != items { items = found }
        selected = nil
    }

    func clear() {
        if !items.isEmpty { items = [] }
        selected = nil
    }

    /// ↑/↓ in the field. Returns false when there is no list, so the field handles the key itself.
    func move(_ step: Int) -> Bool {
        guard !items.isEmpty else { return false }
        switch (selected, step > 0) {
        case (nil, true): selected = 0
        case (nil, false): selected = items.count - 1
        case (let i?, true): selected = i + 1 < items.count ? i + 1 : nil
        case (let i?, false): selected = i > 0 ? i - 1 : nil
        }
        return true
    }

    /// Return in the field: opens the highlighted line, if there is one.
    func submitSelected() -> Bool {
        guard let i = selected, items.indices.contains(i) else { return false }
        open(items[i])
        return true
    }

    func open(_ item: AddressSuggestion) {
        clear()
        switch item.source {
        case .openTab(let id) where store.map.tab(id)?.isClosed == false:
            store.choose(id)
        default:
            if item.url.host != nil { VisitStore.shared.markTyped(item.url) }
            store.open(item.url)
        }
    }
}

/// Drawn under the island's address field.
struct AddressSuggestionList: View {
    @ObservedObject private var model: AddressSuggestions
    let width: CGFloat
    /// What a click on a line does; by default the model opens it like the address bar.
    private let pick: ((AddressSuggestion) -> Void)?

    @MainActor init(model: AddressSuggestions? = nil, width: CGFloat, pick: ((AddressSuggestion) -> Void)? = nil) {
        _model = ObservedObject(wrappedValue: model ?? .shared)
        self.width = width
        self.pick = pick
    }

    var body: some View {
        if !model.items.isEmpty { list }
    }

    private var list: some View {
        VStack(spacing: 1) {
            ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
                SuggestionRow(item: item, highlighted: model.selected == index) {
                    if let pick { pick(item) } else { model.open(item) }
                }
            }
        }
        .padding(5)
        .frame(width: width)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.black))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
        .shadow(color: .black.opacity(0.3), radius: 12, y: 4)
        .environment(\.colorScheme, .dark)
        .foregroundColor(.white)
    }
}

private struct SuggestionRow: View {
    let item: AddressSuggestion
    let highlighted: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        // A tap, not a Button: with full keyboard access a button takes focus on mouse-down, which
        // would end the address edit and fold the island away before the click lands.
        HStack(spacing: 9) {
            FaviconView(url: item.url, size: 14)
            Text(item.title)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            Text(AddressSuggester.plainAddress(item.url))
                .font(.system(size: 11.5))
                .foregroundColor(.white.opacity(0.45))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            badge
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .background(RoundedRectangle(cornerRadius: 9)
            .fill(Color.white.opacity(highlighted ? 0.16 : (hovered ? 0.08 : 0))))
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
        .onHover { hovered = $0 }
    }

    @ViewBuilder private var badge: some View {
        switch item.source {
        case .openTab:
            Image(systemName: "arrow.right.square")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundColor(.white.opacity(0.55))
                .help("Switch to tab")
        case .bookmark:
            Image(systemName: "bookmark.fill")
                .font(.system(size: 10))
                .foregroundColor(.white.opacity(0.5))
        case .history:
            Image(systemName: "clock")
                .font(.system(size: 10))
                .foregroundColor(.white.opacity(0.35))
        }
    }
}
