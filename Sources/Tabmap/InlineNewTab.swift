import AppKit
import SwiftUI
import TabMapCore

/// The "+" in a row's empty slot (EmptyTabSlot) opens a small search field floating just above it.
/// Return opens what was typed as a new tab in that slot; Esc, a click anywhere else, or Return on an
/// empty field puts it away without a tab. One field at a time: another "+" moves it.
@MainActor
final class InlineNewTab: ObservableObject {
    static let shared = InlineNewTab()

    struct Slot: Equatable {
        let trail: TrailID
        let style: MapStyle
        /// Changes on every open, so a field moved to another "+" starts fresh.
        let generation: Int
    }

    @Published private(set) var slot: Slot?
    /// Its own list, so the island's address field keeps its suggestions.
    let suggestions = AddressSuggestions()
    /// The field and its suggestion list, measured from the top-left of the window.
    var frame: CGRect = .zero

    private var generation = 0
    private var mouseMonitor: Any?
    private var store: BrowserStore { BrowserStore.shared }

    var isOpen: Bool { slot != nil }

    func open(trail: TrailID, style: MapStyle) {
        generation += 1
        suggestions.clear()
        frame = .zero
        slot = Slot(trail: trail, style: style, generation: generation)
        installMouseMonitor()
    }

    func cancel() {
        guard slot != nil else { return }
        slot = nil
        frame = .zero
        suggestions.clear()
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
    }

    /// The field for `generation` left the screen (the map closed, or the field moved).
    func fieldGone(_ generation: Int) {
        if slot?.generation == generation { cancel() }
    }

    /// Return in the field: the highlighted suggestion, or what was typed, resolved like the address bar.
    func submit(_ text: String) {
        guard let slot else { return }
        if let i = suggestions.selected, suggestions.items.indices.contains(i) {
            pick(suggestions.items[i])
            return
        }
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty,
              let url = AddressInterpreter.url(from: typed, searchTemplate: store.map.settings.searchTemplate)
        else { cancel(); return }
        if url.host != nil { VisitStore.shared.markTyped(url) }
        open(url, in: slot.trail)
    }

    /// A suggestion clicked or picked with the arrows: an open tab is gone to, anything else opens in the slot.
    func pick(_ item: AddressSuggestion) {
        guard let slot else { return }
        if case .openTab(let id) = item.source, store.map.tab(id)?.isClosed == false {
            cancel()
            store.choose(id)
            return
        }
        if item.url.host != nil { VisitStore.shared.markTyped(item.url) }
        open(item.url, in: slot.trail)
    }

    private func open(_ url: URL, in trail: TrailID) {
        cancel()
        // As in the address bar: a page already in the map is gone to, unless ⌥ is held.
        let copy = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        if !copy, store.jumpToDuplicates, let existing = store.map.duplicate(of: url, from: nil) {
            store.choose(existing)
            return
        }
        store.newTabFromMap(inRow: trail, url: url)
    }

    /// Keys while the field is open go to the field, not the map. Returns true for a map or tab shortcut
    /// that must not act (closing a tab), which the caller swallows.
    func swallows(_ event: NSEvent) -> Bool {
        let shortcuts = Shortcuts.shared
        return shortcuts.matches(.closeTab, event) || shortcuts.matches(.closeCardInMap, event)
            || shortcuts.matches(.closeSelectedInMap, event)
    }

    /// True when `point` (from the window's top-left) is on the field or its list.
    func contains(_ point: CGPoint) -> Bool {
        isOpen && frame.contains(point)
    }

    private func installMouseMonitor() {
        guard mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self, self.isOpen else { return event }
            guard let window = event.window, let content = window.contentView else {
                self.cancel()
                return event
            }
            let p = event.locationInWindow
            if !self.contains(CGPoint(x: p.x, y: content.bounds.height - p.y)) { self.cancel() }
            return event
        }
    }
}

/// Where each row's empty slot is, so the field can float over it.
struct EmptySlotAnchors: PreferenceKey {
    static let defaultValue: [TrailID: Anchor<CGRect>] = [:]
    static func reduce(value: inout [TrailID: Anchor<CGRect>], nextValue: () -> [TrailID: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

/// Drawn over the whole map (TabMapView), placed just above the slot whose "+" was clicked.
struct InlineNewTabOverlay: View {
    @ObservedObject private var inline = InlineNewTab.shared
    let style: MapStyle
    let anchors: [TrailID: Anchor<CGRect>]

    var body: some View {
        GeometryReader { proxy in
            if let slot = inline.slot, slot.style == style, let anchor = anchors[slot.trail] {
                let rect = proxy[anchor]
                let width = min(style == .cards ? 340 : 260, max(proxy.size.width - 8, 120))
                let height = InlineNewTabField.height
                let left = min(max(rect.midX - width / 2, 4), max(proxy.size.width - width - 4, 4))
                // Above the slot, or below it when there is no room above.
                let above = rect.minY - 8 - height
                let top = above >= 0 ? above : rect.maxY + 8
                InlineNewTabField(generation: slot.generation, style: style, width: width)
                    .id(slot.generation)
                    .offset(x: left, y: top)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
            }
        }
        .animation(.easeOut(duration: 0.14), value: inline.slot)
    }
}

struct InlineNewTabField: View {
    static let height: CGFloat = 34

    let generation: Int
    let style: MapStyle
    let width: CGFloat
    @State private var text = ""

    private var inline: InlineNewTab { InlineNewTab.shared }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)
                NativeTextField(
                    text: $text,
                    placeholder: "Search or enter address",
                    fontSize: 13,
                    focusOnAppear: true,
                    onSubmit: { inline.submit(text) },
                    onCancel: { inline.cancel() },
                    complete: { VisitStore.shared.completion(for: $0) },
                    onTyped: { inline.suggestions.typed($0) },
                    onMove: { inline.suggestions.move($0) })
                    .frame(height: 20)
            }
            .padding(.horizontal, 12)
            .frame(width: width, height: Self.height)
            .mapGlass(in: Capsule(), interactive: true)

            AddressSuggestionList(model: inline.suggestions, width: width) { inline.pick($0) }
        }
        .frame(width: width, alignment: .top)
        .background(GeometryReader { g in
            Color.clear
                .onAppear { inline.frame = g.frame(in: .global) }
                .onChange(of: g.frame(in: .global)) { inline.frame = $0 }
        })
        .onDisappear { inline.fieldGone(generation) }
    }
}
