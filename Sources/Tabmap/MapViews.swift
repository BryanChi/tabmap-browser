import SwiftUI
import TabMapCore

// The tab map is drawn the same way in two sizes:
//   the sidebar, always in view, with tabs as small chips
//   the overview (⌘E), full window, with tabs as thumbnail cards
// In both, each row is a trail (X axis: what opened from what) and rows are ordered by
// how recently they were used, or by when they were started (Y axis, `MapSettings.rowOrder`,
// picked from the small menu at the end of the top time label). Below the horizon line are rows that have closed.

enum MapStyle {
    case chips, cards
}

/// One group of rows under a label: a time band for the time orders, or a single group named
/// after the order for the others (Manual, Most time spent, Most tabs).
private struct MapSection: Identifiable {
    let id: String
    let label: String
    var trails: [Trail]
}

struct TabMapView: View {
    @EnvironmentObject private var store: BrowserStore
    let style: MapStyle
    var query: String = ""
    var selection: TabID?
    @ObservedObject private var pull = MapPull.shared

    var body: some View {
        let layout = store.mapLayout(matching: query)
        let now = Date()
        // A live row draws only its open tabs, so one whose only search matches are closed draws nothing.
        let sections = Self.sections(layout.open.filter(\.hasOpenTabs), map: store.map, now: now)
        let history = query.isEmpty ? store.map.historyDays() : []

        VStack(alignment: .leading, spacing: style == .cards ? 28 : 16) {
            // ⌥-scroll up (MapPull.swift): a row-to-be fills in above the others.
            if pull.target == .lane(style) {
                PullGhost(style: style, lane: true, progress: pull.progress)
                    .padding(.leading, style == .cards ? 8 : 4)
                    .id(MapPull.laneGhostID)
                    .transition(.opacity)
            }
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: style == .cards ? 14 : 7) {
                    bandLabel(section.label, sortMenu: section.id == sections.first?.id)
                    ForEach(section.trails) { trail in
                        labelled(trail, archived: false) {
                            TrailRow(trail: trail, style: style, archived: false, selection: selection)
                        }
                        // Rows stack newest first, so a new row (⌘T) drops in from the top.
                        .transition(Self.rowArrival)
                    }
                }
                .transition(Self.rowArrival)
            }

            if !layout.archived.isEmpty || !history.isEmpty {
                horizon(showsHistory: !history.isEmpty)
                ForEach(layout.archived) { trail in
                    labelled(trail, archived: true) {
                        TrailRow(trail: trail, style: style, archived: true, selection: selection)
                    }
                }
            }

            if !history.isEmpty {
                bandLabel("History")
                    .id(MapHistory.anchor(style))
                MapHistorySection(days: history, style: style, now: now) { trail in
                    AnyView(labelled(trail, archived: true) {
                        TrailRow(trail: trail, style: style, archived: true, selection: selection)
                    })
                }
            }

            if layout.isEmpty && history.isEmpty {
                Text(query.isEmpty ? "Nothing here yet. Press ⌘T to start a trail." : "No tabs match “\(query)”.")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .padding(.top, 20)
                    .frame(maxWidth: .infinity)
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.86), value: layout.open.map(\.id))
        .animation(.spring(response: 0.35, dampingFraction: 0.86), value: layout.archived.map(\.id))
        .reportsPullMapFrame(style)
        // The search field a row's empty-slot "+" opens floats over the map, just above that slot.
        .overlayPreferenceValue(EmptySlotAnchors.self) { InlineNewTabOverlay(style: style, anchors: $0) }
    }

    static let rowArrival = AnyTransition.asymmetric(insertion: .move(edge: .top).combined(with: .opacity),
                                                     removal: .opacity)

    /// The row's name (and, in the overview, its summary) just above the row, with the row's controls on hover.
    private func labelled<Row: View>(_ trail: Trail, archived: Bool, @ViewBuilder row: @escaping () -> Row) -> some View {
        var label: AnyView?
        if let name = trail.name, !name.isEmpty {
            label = AnyView(trailLabel(name: name, summary: trail.summary))
        }
        return RowFrame(trail: trail, style: style, archived: archived, label: label, row: row)
    }

    @ViewBuilder
    private func trailLabel(name: String, summary: String?) -> some View {
        switch style {
        case .cards:
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.primary.opacity(0.82))
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            .padding(.leading, 4)
            .help(summary ?? name)
        case .chips:
            Text(name)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.primary.opacity(0.72))
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.leading, 4)
                .help(summary ?? name)
        }
    }

    /// A time group's heading: small spaced capitals and a hairline running to the edge,
    /// so groups read as separate blocks without boxes around them.
    private func bandLabel(_ text: String, sortMenu: Bool = false) -> some View {
        HStack(spacing: 10) {
            Text(text.uppercased())
                .font(.system(size: style == .cards ? 10 : 9, weight: .semibold))
                .tracking(0.9)
                .foregroundColor(.secondary.opacity(0.8))
                .fixedSize()
            Rectangle().fill(Color.primary.opacity(0.07)).frame(height: 1)
            if sortMenu { RowOrderMenu(style: style) }
        }
        .padding(.leading, style == .cards ? 6 : 4)
        .padding(.trailing, 2)
        .reportsBandLabel(text, style: style)
    }

    private func horizon(showsHistory: Bool) -> some View {
        HStack(spacing: 10) {
            Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1)
            Text("CLOSED")
                .font(.system(size: style == .cards ? 10 : 9, weight: .semibold))
                .tracking(0.9)
                .foregroundColor(.secondary.opacity(0.8))
                .fixedSize()
            Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1)
            if showsHistory { MapHistoryButton(style: style) }
        }
        .padding(.top, style == .cards ? 10 : 4)
        .help("Tabs below this line were closed. Click one to bring it back. Closed rows with a single page, and ones you delete or leave unused, are in History further down.")
    }

    private static func sections(_ trails: [Trail], map: TabMap, now: Date) -> [MapSection] {
        let order = map.settings.rowOrder
        guard order.isTimeBased else {
            if trails.isEmpty { return [] }
            let label: String
            switch order {
            case .manual: label = "Your order"
            case .timeSpent: label = "Most time spent"
            default: label = "Most tabs"
            }
            return [MapSection(id: "order-" + order.rawValue, label: label, trails: trails)]
        }
        var sections: [MapSection] = []
        var lastBand: TimeBand?
        for trail in trails {
            let band = TimeBand.band(for: map.sortDate(ofTrail: trail.id), now: now)
            if let last = sections.indices.last, lastBand == band {
                sections[last].trails.append(trail)
            } else {
                sections.append(MapSection(id: "band-\(band.rawValue)", label: band.label, trails: [trail]))
                lastBand = band
            }
        }
        return sections
    }
}

/// What the Y axis sorts rows by, as a faint "↕ LAST USED" at the end of the top time label.
/// Click it for a menu of orders. Saved with the map's settings.
private struct RowOrderMenu: View {
    @EnvironmentObject private var store: BrowserStore
    let style: MapStyle
    @State private var hovered = false

    var body: some View {
        let order = store.map.settings.rowOrder
        Menu {
            Picker("Sort rows by", selection: Binding(
                get: { store.map.settings.rowOrder },
                set: { new in
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.86)) {
                        store.updateSettings { $0.rowOrder = new }
                    }
                })) {
                ForEach(RowOrder.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: style == .cards ? 8 : 7, weight: .semibold))
                if style == .cards || hovered {
                    Text(order.label.uppercased())
                        .font(.system(size: style == .cards ? 10 : 9, weight: .semibold))
                        .tracking(0.9)
                }
            }
            .foregroundColor(.secondary.opacity(hovered ? 0.9 : 0.5))
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovered = $0 }
        .help("Sort rows by: \(order.label.lowercased()). Click to change.")
    }
}

struct TrailRow: View {
    @EnvironmentObject private var store: BrowserStore
    @ObservedObject private var drag = TabDragState.shared
    let trail: Trail
    let style: MapStyle
    let archived: Bool
    let selection: TabID?
    @ObservedObject private var pull = MapPull.shared
    @State private var rowHovered = false

    static let tabArrival = AnyTransition.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity),
                                                     removal: .opacity)

    /// The tabs a row draws: every tab of a closed row, only the open tabs of a live row.
    /// A live row's closed tabs leave the map at once and are found in the row's history (LaneHistoryButton).
    static func shownTabs(of trail: Trail, archived: Bool) -> [MapTab] {
        archived ? trail.tabs : trail.tabs.filter { !$0.isClosed }
    }

    var body: some View {
        // While a tab is dragged, the row already shows it where it would land (TabDrag.swift).
        let preview = drag.preview(leading: Self.shownTabs(of: trail, archived: archived), closed: [],
                                   trailID: trail.id, lookup: { store.map.tab($0) })
        let shown = preview.leading
        let draggedAt = drag.dragging.flatMap { id in shown.firstIndex { $0.id == id } }
        let spacing: CGFloat = style == .cards ? 10 : 4
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        HStack(spacing: spacing) {
                            // Tabs run left to right in the order they opened, so a new one (⌘-click)
                            // slides in from the right.
                            ForEach(Array(shown.enumerated()), id: \.element.id) { i, tab in
                                if inHistory {
                                    historyCell(tab)
                                } else {
                                    placed(tab, acceptsDrops: true,
                                           placeholder: draggedAt.map { $0 < i ? .leading : .trailing },
                                           ghost: preview.ghost == tab.id)
                                        .transition(Self.tabArrival)
                                }
                            }
                        }
                        .animation(.spring(response: 0.35, dampingFraction: 0.86), value: shown.map(\.id))
                        // ⌥-scroll right (MapPull.swift): a tab-to-be fills in past the last open tab.
                        // Otherwise that slot is a click target for a new tab in the row.
                        if pulling {
                            PullGhost(style: style, lane: false, progress: pull.progress)
                                .padding(.leading, spacing)
                                .id(MapPull.tabGhostID)
                                .transition(.opacity)
                        } else if !archived {
                            // The "+" asks what to open first, in a field floating over the slot (InlineNewTab.swift).
                            EmptyTabSlot(style: style, rowHovered: rowHovered) {
                                InlineNewTab.shared.open(trail: trail.id, style: style)
                            }
                            .anchorPreference(key: EmptySlotAnchors.self, value: .bounds) { [trail.id: $0] }
                            .padding(.leading, spacing)
                        }
                    }
                    .padding(style == .cards ? 8 : 4)
                }
                // Cards scrolled past either end stay inside the lane's rounded edge, fading out
                // in the lane's padding rather than running over its border.
                .clipShape(RoundedRectangle(cornerRadius: laneCorner - 1, style: .continuous).inset(by: 1))
                .mask(laneEdgeFade)
            }
            .background(laneBackground)
            .animation(.easeOut(duration: 0.15), value: rowHovered)
            .modifier(LaneDrop(trail: trail, cornerRadius: laneCorner, enabled: !inHistory))
            .opacity(inHistory ? 0.8 : 1)
            .modifier(PullRowReport(trail: trail.id, style: style, enabled: !archived))
            .onHover { rowHovered = $0 }
            .onChange(of: pull.progress) { _ in
                // Keep the growing ghost in view.
                if pulling { proxy.scrollTo(MapPull.tabGhostID, anchor: .trailing) }
            }
            .onChange(of: store.map.activeTabID) { id in
                reveal(id, proxy)
            }
            .onChange(of: selection) { id in
                reveal(id, proxy)
            }
            .onAppear {
                // The map has just opened (often zooming out of the current page): start with the
                // current tab in view, without animation, so the page shrinks onto the right spot.
                revealNow(selection ?? store.map.activeTabID, proxy)
            }
        }
    }

    private func revealNow(_ id: TabID?, _ proxy: ScrollViewProxy) {
        guard let id, trail.tabs.contains(where: { $0.id == id }) else { return }
        proxy.scrollTo(id, anchor: .center)
        // Once more after the first layout pass, when the row knows its width.
        DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center) }
    }

    private func placed(_ tab: MapTab, acceptsDrops: Bool, placeholder: HorizontalEdge? = nil,
                        ghost: Bool = false) -> some View {
        cell(tab)
            .overlay(alignment: .topTrailing) { DownloadBadge(tabID: tab.id, style: style) }
            .tabDragDrop(tab: tab, cornerRadius: style == .cards ? TabCard.corner : TabChip.corner, acceptsDrops: acceptsDrops,
                         placeholder: tab.id == drag.dragging ? nil : placeholder)
            .opacity(ghost ? 0 : 1)
            .modifier(SplitMarker(tab: tab, trail: trail, style: style))
            .mapSelectionMark(tab.id, style: style)
            .keyHintSpot("tab:\(tab.id.uuidString)", scope: style == .cards ? .map : .page, edge: .topLeading)
            .id(tab.id)
            .contentShape(Rectangle())
            .onTapGesture { store.choose(tab.id) }
            .contextMenu { menu(tab) }
            .help(tooltip(tab))
    }

    /// The row is drawn in the map's history, below the closed section.
    private var inHistory: Bool { archived && trail.isInHistory }

    /// A page in a history lane: not draggable, selectable or a drop target, just a way back.
    private func historyCell(_ tab: MapTab) -> some View {
        cell(tab)
            .id(tab.id)
            .contentShape(Rectangle())
            .onTapGesture { store.choose(tab.id) }
            .contextMenu {
                Button("Reopen Row and Open This Page") { store.choose(tab.id) }
                Button("Reopen Just This Tab") { store.editMap { $0.reopen([tab.id]) } }
                Divider()
                Button("Forget This Tab") { store.forgetTab(tab.id) }
                Button("Delete Row Permanently…") { RowControls.shared.confirmDeleteRow(trail.id) }
            }
            .help(tooltip(tab))
    }

    private var pulling: Bool { !archived && pull.target == .tab(trail.id, style) }

    private var laneCorner: CGFloat { style == .cards ? 16 : 10 }

    /// The tray's rim: in shadow along the top, catching light along the bottom lip.
    private static let lip = LinearGradient(
        stops: [.init(color: .black.opacity(0.35), location: 0),
                .init(color: .white.opacity(0.03), location: 0.5),
                .init(color: .white.opacity(0.16), location: 1)],
        startPoint: .top, endPoint: .bottom)

    /// Opaque in the middle, fading to clear across the lane's side padding.
    private var laneEdgeFade: some View {
        let fade: CGFloat = style == .cards ? 8 : 4
        return HStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: fade)
            Color.black
            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: fade)
        }
    }

    /// Each row sits on its own faint plate with a hairline edge, so neighbouring rows read as
    /// separate lanes on the black window. The current row's plate is a step brighter, and a
    /// hovered one lifts a little. Closed rows stay flatter than live ones.
    private var laneBackground: some View {
        let shape = RoundedRectangle(cornerRadius: laneCorner, style: .continuous)
        // Darker on the current row, a little lighter under the pointer.
        let depth: Double = archived ? 0.16 : (isActiveTrail ? 0.34 : (rowHovered ? 0.2 : 0.26))
        // A recessed tray: the blur behind is frosted out, darkened, and shaded from the top edge
        // inward, with a thin highlight along the bottom lip. Cards sit in it and rise out of it on
        // hover, while the glass controls float above everything.
        return shape.fill(.ultraThinMaterial)
            .overlay(shape.fill(Color.black.opacity(depth)))
            .overlay(shape.fill(Color.black.opacity(0.0001)
                .shadow(.inner(color: .black.opacity(0.55), radius: 7, y: 3))))
            .overlay(shape.strokeBorder(Self.lip, lineWidth: 1))
            .overlay {
                if isActiveTrail && !archived {
                    shape.strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 1)
                }
            }
            // Closed rows get diagonal hatching: set aside, but no dimmer.
            .overlay {
                if archived { TextureFill(texture: .hatch, opacity: 0.1).clipShape(shape) }
            }
    }

    private var isActiveTrail: Bool {
        guard let active = store.map.activeTabID else { return false }
        return trail.tabs.contains { $0.id == active }
    }

    private func reveal(_ id: TabID?, _ proxy: ScrollViewProxy) {
        guard let id, trail.tabs.contains(where: { $0.id == id }) else { return }
        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
    }

    @ViewBuilder
    private func cell(_ tab: MapTab) -> some View {
        let isActive = tab.id == store.map.activeTabID
        let isSelected = tab.id == selection
        switch style {
        case .chips:
            TabChip(tab: tab,
                    isActive: isActive,
                    isLoaded: store.isLoaded(tab.id),
                    // In a live row a closed tab shrinks to its icon but keeps its place.
                    collapsed: tab.isClosed && !archived)
        case .cards:
            TabCard(tab: tab,
                    isActive: isActive,
                    isSelected: isSelected,
                    isLoaded: store.isLoaded(tab.id),
                    image: inHistory ? nil : store.snapshot(for: tab.id),
                    version: store.snapshotVersions[tab.id] ?? 0)
        }
    }

    @ViewBuilder
    private func menu(_ tab: MapTab) -> some View {
        MapSelectionMenuItems(tab: tab)
        if tab.isClosed {
            Button("Reopen") { store.choose(tab.id) }
            Button("Forget This Tab") { store.forgetTab(tab.id) }
        } else {
            Button("Go to Tab") { store.choose(tab.id) }
            SplitMenuItems(tab: tab)
            if trail.tabs.count > 1 {
                Button("Move to New Row") { store.moveTab(tab.id, to: .newTrail) }
            }
            Button(tab.pinned ? "Unpin" : "Pin (Never Auto-Close)") { store.togglePin(tab.id) }
            MuteMenuItem(tabID: tab.id)
            if !tab.isBlank {
                Button("Keep in Dock") {
                    store.choose(tab.id)
                    AppDock.shared.keepCurrentTabInDock()
                }
            }
            Divider()
            Button("Close Tab") { store.closeTab(tab.id) }
        }
        DownloadMenuItems(tabID: tab.id)
    }

    private func tooltip(_ tab: MapTab) -> String {
        var lines = [tab.displayTitle]
        if let url = tab.url?.absoluteString, url != tab.displayTitle { lines.append(url) }
        if let note = store.sourceNote(for: tab) { lines.append(note) }
        if tab.isClosed { lines.append("Closed. Click to reopen.") }
        return lines.joined(separator: "\n")
    }
}

/// The clock button in a live row's header: the row's history, its closed tabs (most recently closed
/// first). The map itself only draws a live row's open tabs. Click a page to bring it back into the row.
struct LaneHistoryButton: View {
    @EnvironmentObject private var store: BrowserStore
    let trailID: TrailID
    let style: MapStyle
    @State private var showing = false

    private let rowHeight: CGFloat = 28

    /// The row's closed pages, most recently closed first, read from the whole map (not a search-filtered row).
    static func closedTabs(of trail: Trail?) -> [MapTab] {
        guard let trail, trail.hasOpenTabs else { return [] }
        return trail.tabs.filter { $0.isClosed && !$0.isBlank }
            .sorted { ($0.closedAt ?? .distantPast) > ($1.closedAt ?? .distantPast) }
    }

    var body: some View {
        let tabs = Self.closedTabs(of: store.map.trail(trailID))
        if !tabs.isEmpty {
            Button { showing = true } label: {
                Image(systemName: "clock.arrow.circlepath")
                    .frame(width: 14, height: 14)
                    .mapGlassBubble(style == .cards ? 24 : 20)
            }
            .buttonStyle(.plain)
            .help("History of this row: \(tabs.count) closed \(tabs.count == 1 ? "tab" : "tabs")")
            .popover(isPresented: $showing, arrowEdge: .bottom) { list(tabs) }
            .onChange(of: showing) { open in
                // Keep the row's buttons out (and this button still) while the list is open.
                if open { RowHoverHold.shared.trail = trailID }
                else if RowHoverHold.shared.trail == trailID { RowHoverHold.shared.trail = nil }
            }
        }
    }

    private func list(_ tabs: [MapTab]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Closed in this row")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer()
                if tabs.count > 1 {
                    Button("Reopen All") {
                        showing = false
                        store.editMap { $0.reopen(tabs.map(\.id)) }
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 4)
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(tabs) { tab in entry(tab) }
                }
                .padding(.bottom, 6)
            }
            .frame(height: min(320, CGFloat(tabs.count) * rowHeight + 6))
        }
        .frame(width: 320)
    }

    private func entry(_ tab: MapTab) -> some View {
        HStack(spacing: 8) {
            Button {
                showing = false
                store.choose(tab.id)
            } label: {
                HStack(spacing: 8) {
                    FaviconView(url: tab.url, size: 14)
                    Text(tab.displayTitle)
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if let closed = tab.closedAt {
                        Text(Self.relative.localizedString(for: closed, relativeTo: Date()))
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .fixedSize()
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help((tab.url?.absoluteString ?? tab.displayTitle) + "\nClick to reopen in this row.")
            Button { store.forgetTab(tab.id) } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .help("Forget this tab")
        }
        .padding(.horizontal, 10)
        .frame(height: rowHeight)
    }

    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f
    }()
}

struct TabChip: View {
    let tab: MapTab
    let isActive: Bool
    let isLoaded: Bool
    let collapsed: Bool
    @State private var hovered = false

    static let corner: CGFloat = 7

    var body: some View {
        HStack(spacing: 6) {
            if !collapsed, let app = tab.sourceApp { SourceAppIcon(app: app, size: 14) }
            FaviconView(url: tab.url, size: 14)
                .overlay(alignment: .bottomTrailing) {
                    // A shrunk closed tab only has room for a badge.
                    if collapsed, let app = tab.sourceApp { SourceAppIcon(app: app, size: 9).offset(x: 3, y: 3) }
                }
            if !collapsed {
                Text(tab.displayTitle)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if tab.pinned {
                    Image(systemName: "pin.fill").font(.system(size: 8))
                }
            }
        }
        .padding(.horizontal, collapsed ? 5 : 8)
        .padding(.vertical, 5)
        .frame(maxWidth: collapsed ? nil : 150, alignment: .leading)
        .fixedSize(horizontal: true, vertical: false)
        .background(
            RoundedRectangle(cornerRadius: Self.corner, style: .continuous)
                .fill(isActive ? Color.accentColor : Color.primary.opacity(hovered ? 0.12 : 0.06))
        )
        .foregroundColor(isActive ? .white : .primary.opacity(hovered ? 1 : 0.86))
        .opacity(tab.isClosed ? 0.45 : (isLoaded || isActive || hovered ? 1 : 0.72))
        .shadow(color: .black.opacity(hovered ? 0.4 : 0), radius: 4, y: 2)
        .scaleEffect(hovered ? 1.06 : 1)
        .onHover { hovered = $0 }
        .animation(.spring(response: 0.26, dampingFraction: 0.62), value: hovered)
    }
}

struct TabCard: View {
    let tab: MapTab
    let isActive: Bool
    let isSelected: Bool
    let isLoaded: Bool
    let image: NSImage?
    /// Only here so the card redraws when a new thumbnail is saved.
    let version: Int
    @State private var hovered = false

    static let corner: CGFloat = 10
    private let width: CGFloat = 208
    private let height: CGFloat = 130

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                Color(nsColor: .controlBackgroundColor)
                if image == nil {
                    // No thumbnail yet: a soft dot grid behind the site icon instead of a flat box.
                    TextureFill(texture: .dots, opacity: 0.12)
                }
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: width, height: height, alignment: .top)
                        .clipped()
                        .saturation(tab.isClosed ? 0 : 1)
                } else {
                    FaviconView(url: tab.url, size: 36)
                }
                // A playing video shows live here while the overview is open (MediaActivity.swift).
                if !tab.isClosed { LiveVideoLayer(tabID: tab.id) }
            }
            .frame(width: width, height: height)
            .overlay(alignment: .topLeading) { SourceAppCorner(app: tab.sourceApp) }
            // Playing or muted: a speaker to mute / unmute (TabAudio.swift).
            .overlay(alignment: .bottomTrailing) {
                if soundShown { TabSoundButton(tabID: tab.id, size: 11, chip: true).padding(6) }
            }
            .reportsCardFrame(for: tab.id)
            .clipShape(RoundedRectangle(cornerRadius: Self.corner, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Self.corner, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: borderWidth)
            )
            // A soft drop shadow lifts the thumbnail off its lane; a little more under the pointer.
            .shadow(color: .black.opacity(hovered ? 0.55 : 0.35), radius: hovered ? 9 : 5, y: hovered ? 5 : 2)
            .modifier(SoundGlow(tabID: tab.id, enabled: soundShown))

            HStack(spacing: 6) {
                FaviconView(url: tab.url, size: 14)
                Text(tab.displayTitle)
                    .font(.system(size: 12, weight: isActive ? .semibold : .regular))
                    .foregroundColor(.primary.opacity(isActive || isSelected || hovered ? 1 : 0.78))
                    .lineLimit(1)
                Spacer(minLength: 0)
                SoundBars(tabID: tab.id, enabled: soundShown)
                if tab.pinned {
                    Image(systemName: "pin.fill").font(.system(size: 9)).foregroundColor(.secondary)
                }
                if !tab.isClosed && !isLoaded && !isActive {
                    Image(systemName: "moon.fill").font(.system(size: 9)).foregroundColor(.secondary)
                        .help("Asleep: the page reloads when you come back")
                }
            }
            .frame(width: width, alignment: .leading)
        }
        .opacity(tab.isClosed ? 0.6 : 1)
        // Under the pointer a card pops: it grows a little and lifts on a deeper shadow.
        .scaleEffect(hovered ? 1.04 : 1, anchor: .center)
        .onHover { hovered = $0 }
        .animation(.spring(response: 0.28, dampingFraction: 0.62), value: hovered)
        // A tab a link just opened pops into its row (NewTabHop.swift).
        .modifier(NewTabPop(tabID: tab.id))
    }

    /// Only a page that is still in memory can be making sound.
    private var soundShown: Bool { !tab.isClosed && (isLoaded || isActive) }

    private var borderColor: Color {
        if isSelected { return .accentColor }
        if isActive { return Color.accentColor.opacity(0.75) }
        return Color.primary.opacity(hovered ? 0.3 : 0.1)
    }

    private var borderWidth: CGFloat {
        if isSelected { return 2.5 }
        return isActive ? 2 : 1
    }
}

// MARK: Sidebar

/// Lets tabs be dropped on a row, when it takes them.
private struct LaneDrop: ViewModifier {
    let trail: Trail
    let cornerRadius: CGFloat
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled { content.trailDrop(trail: trail, cornerRadius: cornerRadius) } else { content }
    }
}

/// Pinned, it sits beside the page; `floating`, it slides in over the page from the left edge.
struct MapSidebar: View {
    @EnvironmentObject private var store: BrowserStore
    let floating: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Tab Map")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button { store.sidebarShown.toggle() } label: {
                    Image(systemName: store.sidebarShown ? "pin.slash" : "pin")
                }
                .help(store.sidebarShown ? "Unpin the map sidebar (⇧⌘S)" : "Pin the map sidebar open (⇧⌘S)")
                Button { store.newTrail() } label: { Image(systemName: "plus") }
                    .help("New trail (⌘T)")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 12)
            .padding(.top, 34 - Self.inset) // clear of the window buttons
            .padding(.bottom, 10)
            .background(WindowDragArea()) // the header moves the window; its buttons stay clickable

            AppDockStrip()

            MergeSuggestionBanner(advisor: store.mergeAdvisor, compact: true)
            RowClosedBanner(compact: true)
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    TabMapView(style: .chips)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .overlay(alignment: .top) { NewTrailDropStrip(style: .chips) }
                .modifier(PullLaneReveal(style: .chips, proxy: proxy))
                .modifier(MapHistoryScroll(style: .chips, proxy: proxy))
                .stickyBandPill(style: .chips, topInset: 0)
            }
        }
        // The map floats as a rounded glass panel, inset from the window's edges.
        .clipShape(RoundedRectangle(cornerRadius: Self.corner, style: .continuous))
        .mapGlass(in: RoundedRectangle(cornerRadius: Self.corner, style: .continuous))
        .padding(Self.inset)
        .background {
            if !floating { MapBackdrop() }
        }
    }

    static let inset: CGFloat = 8
    static let corner: CGFloat = 18
}

// MARK: Overview

struct MapOverview: View {
    @EnvironmentObject private var store: BrowserStore
    /// Height of the floating glass bar; the map scrolls beneath it.
    @State private var headerHeight: CGFloat = 82

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    // Banners scroll with the map, starting just under the floating bar.
                    if store.overviewQuery.isEmpty { MergeSuggestionBanner(advisor: store.mergeAdvisor, compact: false) }
                    RowClosedBanner(compact: false)
                    AppDockOverviewRow()
                    TabMapView(style: .cards, query: store.overviewQuery, selection: store.overviewSelection)
                        .padding(20)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .mapSelectionContent()
                    // Pages from history that match the search (MapHistoryResults.swift).
                    if !store.overviewQuery.isEmpty { MapHistoryResultsList() }
                }
                .padding(.top, headerHeight)
            }
            .overlay { MapSelectionLayer() }
            .overlay(alignment: .top) { NewTrailDropStrip(style: .cards).padding(.top, headerHeight) }
            .modifier(PullLaneReveal(style: .cards, proxy: proxy))
            .modifier(MapHistoryScroll(style: .cards, proxy: proxy))
            .stickyBandPill(style: .cards, topInset: headerHeight)
            .onChange(of: store.overviewSelection) { id in
                guard let id else { return }
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id) }
            }
            .onAppear {
                // Zooming out into the map: the current tab's card is always in view, at once
                // (no animation), so the shrinking page lands on it.
                guard let id = store.overviewSelection ?? store.map.activeTabID else { return }
                proxy.scrollTo(id, anchor: .center)
                DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center) }
            }
        }
        .overlay(alignment: .top) { header }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MapBackdrop())
        .onChange(of: store.overviewQuery) { _ in store.overviewQueryChanged() }
    }

    /// The search field as a glass capsule floating over the map.
    private var header: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                NativeTextField(text: $store.overviewQuery,
                                placeholder: "Search tabs and groups",
                                fontSize: 15,
                                focusOnAppear: true)
                    .frame(height: 22)
                Text("arrows to move · return to open · ⌘W to close · esc to dismiss")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, 18)
            .frame(height: 44)
            .frame(maxWidth: 860)
            .mapGlass(in: Capsule())
            .padding(.horizontal, 20)
        }
        .padding(.top, 34) // clear of the window buttons
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity)
        .background(alignment: .top) {
            // The strip the window buttons sit in still moves the window.
            WindowDragArea().frame(height: 30)
        }
        .background(GeometryReader { g in
            Color.clear.onAppear { headerHeight = g.size.height }
                .onChange(of: g.size.height) { headerHeight = $0 }
        })
    }
}

