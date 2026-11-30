import AppKit
import SwiftUI
import TabMapCore

// The emoji picker for a row's mark: a search field, category tabs, and a grid of every emoji
// (EmojiCatalog in TabMapCore). Opened by right-clicking a row's star or mark, or "Mark with Emoji…".
// Click an emoji to mark the row; Return takes the first search result; Esc closes.

/// The last marks used, newest first. Kept in this profile's defaults.
@MainActor
final class EmojiRecents: ObservableObject {
    static let shared = EmojiRecents()
    private static let key = "RowMarkRecentEmoji"

    @Published private(set) var list: [String]

    private init() {
        list = UserDefaults.standard.stringArray(forKey: Self.key) ?? []
    }

    func use(_ mark: String) {
        list = EmojiCatalog.recents(adding: mark, to: list)
        UserDefaults.standard.set(list, forKey: Self.key)
    }

    /// Shown under "Recent" until something has been used.
    static let starters = ["⭐️", "🔥", "📌", "💡", "✅", "❤️", "📚", "🛒", "✈️", "💼", "🎵", "🎮", "🧪", "📝", "🏠", "💰"]
}

struct EmojiPicker: View {
    let trail: Trail
    @ObservedObject private var recents = EmojiRecents.shared
    @State private var query = ""
    @State private var category: EmojiCategory = .recent
    @State private var hovered: Emoji?
    @FocusState private var searchFocused: Bool

    private let columns = Array(repeating: GridItem(.fixed(30), spacing: 2), count: 10)

    var body: some View {
        VStack(spacing: 0) {
            TextField("Search emoji", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .onSubmit { if let first = results.first { pick(first.character) } }
                .onExitCommand { close() }
                .onChange(of: query) { typed in
                    // The Character Viewer types into this field: anything emoji-like that lands here is the pick.
                    if let last = typed.trimmingCharacters(in: .whitespaces).last, Self.isEmoji(last) {
                        pick(String(last))
                    }
                }
                .padding([.horizontal, .top], 10)
                .padding(.bottom, 6)

            ScrollViewReader { proxy in
                VStack(spacing: 0) {
                    if query.isEmpty {
                        tabs(proxy)
                        Divider()
                    }
                    ScrollView {
                        if query.isEmpty {
                            LazyVGrid(columns: columns, alignment: .leading, spacing: 2, pinnedViews: [.sectionHeaders]) {
                                ForEach(EmojiCategory.allCases, id: \.self) { section in
                                    Section {
                                        ForEach(characters(in: section), id: \.self) { cell($0) }
                                    } header: {
                                        header(section.title).id(section)
                                    }
                                }
                            }
                            .padding(.horizontal, 8)
                        } else if results.isEmpty {
                            Text("No emoji match “\(query)”.")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .padding(.top, 30)
                        } else {
                            LazyVGrid(columns: columns, alignment: .leading, spacing: 2) {
                                ForEach(results, id: \.character) { cell($0.character) }
                            }
                            .padding(8)
                        }
                    }
                }
            }

            Divider()
            HStack(spacing: 8) {
                Text(hovered?.name.capitalized ?? " ")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                if trail.mark != nil {
                    Button("Remove Mark") {
                        RowControls.shared.setMark(trail.id, nil)
                    }
                }
                Button("Character Viewer…") {
                    searchFocused = true
                    NSApp.orderFrontCharacterPalette(nil)
                }
                .help("For anything not listed here, such as skin tones")
            }
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
        }
        .frame(width: 336, height: 380)
        .onExitCommand { close() }
        .onAppear { DispatchQueue.main.async { searchFocused = true } }
    }

    private var results: [Emoji] { EmojiCatalog.search(query) }

    private func characters(in section: EmojiCategory) -> [String] {
        if section == .recent { return recents.list.isEmpty ? EmojiRecents.starters : recents.list }
        return EmojiCatalog.emoji(in: section).map(\.character)
    }

    private func tabs(_ proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 0) {
            ForEach(EmojiCategory.allCases, id: \.self) { tab in
                Button {
                    category = tab
                    proxy.scrollTo(tab, anchor: .top)
                } label: {
                    Image(systemName: tab.symbolName)
                        .font(.system(size: 12))
                        .foregroundColor(category == tab ? .accentColor : .secondary)
                        .frame(maxWidth: .infinity, minHeight: 24)
                        .background(RoundedRectangle(cornerRadius: 5)
                            .fill(category == tab ? Color.accentColor.opacity(0.12) : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(tab.title)
            }
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 4)
    }

    private func header(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
            .padding(.leading, 2)
            .background(.regularMaterial)
    }

    private func cell(_ character: String) -> some View {
        EmojiCell(character: character, selected: trail.mark == character) { inside in
            if inside {
                hovered = EmojiCatalog.all.first { $0.character == character }
            } else if hovered?.character == character {
                hovered = nil
            }
        } action: {
            pick(character)
        }
    }

    private func pick(_ character: String) {
        RowControls.shared.setMark(trail.id, character)
        close()
    }

    private func close() {
        RowControls.shared.pickingMark = nil
    }

    /// True for a character drawn as emoji (not a digit or letter that merely can be).
    static func isEmoji(_ character: Character) -> Bool {
        let scalars = character.unicodeScalars
        guard let first = scalars.first, first.properties.isEmoji else { return false }
        return first.properties.isEmojiPresentation || scalars.count > 1 && first.value > 0x7F
    }
}

private struct EmojiCell: View {
    let character: String
    let selected: Bool
    let onHover: (Bool) -> Void
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(character)
                .font(.system(size: 20))
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(selected ? Color.accentColor.opacity(0.25)
                                   : hovering ? Color.primary.opacity(0.1) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hovering = inside
            onHover(inside)
        }
    }
}

/// Catches right-clicks (and control-clicks) on the view it overlays, letting every other click through.
struct RightClickCatcher: NSViewRepresentable {
    let action: () -> Void

    final class CatchView: NSView {
        var action: () -> Void = {}

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent else { return nil }
            let rightClick = event.type == .rightMouseDown || event.type == .rightMouseUp
            let controlClick = (event.type == .leftMouseDown || event.type == .leftMouseUp)
                && event.modifierFlags.contains(.control)
            return rightClick || controlClick ? super.hitTest(point) : nil
        }

        override func rightMouseDown(with event: NSEvent) { action() }
        override func mouseDown(with event: NSEvent) { action() }
        override func menu(for event: NSEvent) -> NSMenu? { nil }
    }

    func makeNSView(context: Context) -> CatchView {
        let view = CatchView()
        view.action = action
        return view
    }

    func updateNSView(_ view: CatchView, context: Context) { view.action = action }
}

extension View {
    /// Runs `action` on a right-click or control-click instead of showing a context menu.
    func onRightClick(_ action: @escaping () -> Void) -> some View {
        overlay(RightClickCatcher(action: action))
    }
}
