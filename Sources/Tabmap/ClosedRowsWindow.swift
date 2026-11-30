import AppKit
import SwiftUI
import TabMapCore

// The closed-rows history: a window, opened from the trash button in the tab map, that lists the
// closed rows the map no longer shows. Those are closed rows with a single page, rows deleted from
// the map's closed section, and closed rows left unused for the time set in Settings.
// From here a row can be reopened, put back in the map's closed section, or forgotten for good.

@MainActor
final class ClosedRowsWindow: NSObject, NSWindowDelegate {
    static let shared = ClosedRowsWindow()

    private var window: NSWindow?

    func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let store = BrowserStore.shared
        let view = ClosedRowsView()
            .environmentObject(store)
            .environmentObject(store.favicons)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 620),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = "Closed Rows"
        window.contentView = NSHostingView(rootView: view)
        window.contentMinSize = NSSize(width: 420, height: 320)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setFrameAutosaveName("ClosedRowsWindow")
        if !window.setFrameUsingName("ClosedRowsWindow") { window.center() }
        self.window = window
        window.makeKeyAndOrderFront(nil)
    }

    func toggle() {
        if let window, window.isVisible { window.close() } else { show() }
    }

    func windowWillClose(_ notification: Notification) {
        // Built again next time, so a closed window does not keep watching the map.
        window = nil
    }
}

struct ClosedRowsView: View {
    @EnvironmentObject private var store: BrowserStore
    @State private var query = ""
    @State private var confirmingClear = false

    var body: some View {
        let rows = store.map.historyRows(matching: query)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                TextField("Search closed rows", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                if !store.map.historyRows().isEmpty {
                    Button("Delete All…") { confirmingClear = true }
                        .controlSize(.small)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()

            if rows.isEmpty {
                Spacer()
                Text(query.isEmpty ? "No closed rows here yet." : "No closed rows match “\(query)”.")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                Spacer()
            } else {
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(rows) { trail in
                            ClosedRowEntry(trail: trail)
                        }
                    }
                    .padding(12)
                }
            }

            Divider()
            Text(footnote)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        }
        .frame(minWidth: 420, minHeight: 320)
        .confirmationDialog("Delete every row in Closed Rows?", isPresented: $confirmingClear) {
            Button("Delete All", role: .destructive) {
                for trail in store.map.historyRows() { RowControls.shared.forgetRow(trail.id) }
            }
        } message: {
            Text("Their pages are forgotten for good. This cannot be undone.")
        }
    }

    private var footnote: String {
        let settings = store.map.settings
        let kept = settings.historyAfter > 0
            ? "Closed rows with a single page, rows you delete from the map, and closed rows unused for \(Self.duration(settings.historyAfter)) are kept here."
            : "Closed rows with a single page and rows you delete from the map are kept here."
        return kept + " Pages are forgotten for good \(Self.duration(settings.purgeAfter)) after they close."
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let f = DateComponentsFormatter()
        f.allowedUnits = [.year, .month, .weekOfMonth, .day, .hour, .minute]
        f.maximumUnitCount = 1
        f.unitsStyle = .full
        return f.string(from: seconds) ?? "a while"
    }
}

/// One closed row in the history: its name, when it left the map, and its pages.
private struct ClosedRowEntry: View {
    @EnvironmentObject private var store: BrowserStore
    let trail: Trail
    @State private var hovering = false

    private static let shownTabs = 6

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if let mark = trail.mark { Text(mark).font(.system(size: 12)) }
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(when)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize()
                Spacer(minLength: 8)
                buttons
            }
            ForEach(trail.pageTabs.prefix(Self.shownTabs)) { tab in
                Button { reopen(tab: tab.id) } label: {
                    HStack(spacing: 8) {
                        FaviconView(url: tab.url, size: 14)
                        Text(tab.displayTitle)
                            .font(.system(size: 12))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help((tab.url?.absoluteString ?? tab.displayTitle) + "\nClick to reopen this page.")
            }
            if trail.pageTabs.count > Self.shownTabs {
                Text("and \(trail.pageTabs.count - Self.shownTabs) more")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .padding(.leading, 22)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(hovering ? 0.07 : 0.04)))
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Reopen Row") { reopenRow() }
            if trail.pageTabs.count >= 2 {
                Button("Put Back in Tab Map") { RowControls.shared.restoreFromHistory(trail.id) }
            }
            Divider()
            Button("Delete Forever") { RowControls.shared.forgetRow(trail.id) }
        }
    }

    private var buttons: some View {
        HStack(spacing: 10) {
            icon("arrow.uturn.backward", help: "Reopen this row") { reopenRow() }
            if trail.pageTabs.count >= 2 {
                icon("tray.and.arrow.up", help: "Put back in the tab map's closed section") {
                    RowControls.shared.restoreFromHistory(trail.id)
                }
            }
            icon("trash", help: "Delete forever") { RowControls.shared.forgetRow(trail.id) }
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundColor(.secondary)
    }

    private func icon(_ name: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var title: String {
        if let name = trail.name, !name.isEmpty { return name }
        return trail.pageTabs.first?.displayTitle ?? "Row"
    }

    private var when: String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f.localizedString(for: trail.leftMapAt, relativeTo: Date())
    }

    private func reopenRow() {
        RowControls.shared.reopenRow(trail.id)
        showMainWindow()
    }

    private func reopen(tab id: TabID) {
        store.choose(id)
        showMainWindow()
    }

    private func showMainWindow() {
        store.window?.makeKeyAndOrderFront(nil)
    }
}
