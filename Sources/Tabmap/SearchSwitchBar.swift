import SwiftUI
import WebKit
import TabMapCore

/// The sites in the search switch bar, in order, as the person has edited them.
@MainActor
final class SearchSwitchSites: ObservableObject {
    static let shared = SearchSwitchSites()
    private static let key = "searchSwitch.sites"

    @Published var sites: [SearchSwitch.Target] {
        didSet { save() }
    }

    /// Sites found by typing their name in the bar's search field: what their search address
    /// turned out to be, so the next time is instant.
    @Published private(set) var learned: [SearchSwitch.Target] {
        didSet {
            if let data = try? JSONEncoder().encode(learned) { UserDefaults.standard.set(data, forKey: Self.learnedKey) }
        }
    }
    private static let learnedKey = "searchSwitch.learned"

    /// Tabs that went to a site from the bar, with the query they took. Chat sites drop the query
    /// from their address once the chat starts, so this keeps the bar on them while the tab stays there.
    @Published private(set) var carried: [TabID: (query: String, target: SearchSwitch.Target)] = [:]

    func carry(_ query: String, to target: SearchSwitch.Target, in tab: TabID) {
        carried[tab] = (query, target)
    }

    private init() {
        learned = UserDefaults.standard.data(forKey: Self.learnedKey)
            .flatMap { try? JSONDecoder().decode([SearchSwitch.Target].self, from: $0) } ?? []
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([SearchSwitch.Target].self, from: data) {
            sites = saved
        } else {
            sites = SearchSwitch.targets
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(sites) { UserDefaults.standard.set(data, forKey: Self.key) }
    }

    func setHidden(_ id: String, _ hidden: Bool) {
        guard let i = sites.firstIndex(where: { $0.id == id }) else { return }
        sites[i].hidden = hidden
    }

    /// Moves a site one place left or right among the ones the bar shows.
    func nudge(_ id: String, by step: Int) {
        let shown = sites.indices.filter { !sites[$0].hidden }
        guard let at = shown.firstIndex(where: { sites[$0].id == id }),
              shown.indices.contains(at + step) else { return }
        sites.swapAt(shown[at], shown[at + step])
    }

    func remove(_ id: String) { sites.removeAll { $0.id == id } }

    func add(name: String, template: String) {
        sites.append(SearchSwitch.Target(id: "custom-\(UUID().uuidString)", name: name, template: template))
    }

    func restoreDefaults() { sites = SearchSwitch.targets }

    func learn(name: String, template: String) {
        learned.removeAll { $0.template == template || $0.host == SearchSwitch.Target(id: "", name: "", template: template).host }
        learned.insert(SearchSwitch.Target(id: "learned-\(UUID().uuidString)", name: name, template: template), at: 0)
        if learned.count > 60 { learned.removeLast(learned.count - 60) }
    }

    /// Where to search `query` on the site named `input`. A site in the bar, learned before or in
    /// the catalog goes straight to its results page. Otherwise the site's OpenSearch description
    /// is read; failing that, its home page opens and its own search box gets the query, and
    /// with no box there the engine searches the site instead.
    func destination(for input: String, query: String, searchTemplate: String) async -> URL? {
        if let known = SearchSwitch.suggestions(for: input, sites: sites, learned: learned, limit: 1).first,
           isStrong(input, known) {
            return SearchSwitch.url(for: known, query: query)
        }
        // A site you have been to: its address as you used it, and where on it you usually start.
        let typedSite = input.contains(".") ? nil : VisitStore.shared.completion(for: input.lowercased())
        guard let host = SearchSwitch.guessHost(typedSite ?? input) else { return nil }
        let site = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        let visited = VisitStore.shared.index.entries.keys.filter { $0.hasPrefix(site + "/") }
        let path = SearchSwitch.homePath(visited: Array(visited))
        let name = SearchSwitch.suggestedName(for: "https://\(host)/")
        let region = Locale.current.region?.identifier
        let language = Locale.current.language.languageCode?.identifier
        // Read from the site's pages first (about a second): OpenSearch, or its search form,
        // past a country picker if there is one.
        if let template = await Self.staticTemplate(host: host, path: path, region: region, language: language) {
            learn(name: name, template: template)
            return SearchSwitch.url(for: SearchSwitch.Target(id: "", name: name, template: template), query: query)
        }
        // Out of sight, the site's own search box gets the query; its results address is learned,
        // and only that page opens in the tab. Failing that, the engine searches the site.
        let fallback = SearchSwitch.siteSearch(host: host, query: query, searchTemplate: searchTemplate)
        guard let start = SearchSwitch.boxSearch(host: host, path: path, query: query, fallback: nil,
                                                 region: region, language: language),
              let results = await SearchSwitchProbe.results(from: start, query: query) else { return fallback }
        if let template = SearchSwitch.template(from: results.absoluteString, query: query) {
            learn(name: name, template: template)
        }
        return results
    }

    /// A typed name that clearly means a known site ("you" → YouTube), not just shares letters with it.
    private func isStrong(_ input: String, _ site: SearchSwitch.Target) -> Bool {
        let typed = input.trimmingCharacters(in: .whitespaces).lowercased()
        let host = (site.host ?? "").lowercased()
        let bareHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        return site.name.lowercased().hasPrefix(typed) || bareHost.hasPrefix(typed)
            || site.name.lowercased().split(separator: " ").contains { $0.hasPrefix(typed) }
    }

    /// A site's search address read from its pages without running them: an OpenSearch
    /// description, or the search form. On a country picker, the link for `region` is followed once.
    private static func staticTemplate(host: String, path: String, region: String?, language: String?) async -> String? {
        let session = URLSession(configuration: .ephemeral)
        func get(_ url: URL) async -> (String, URL)? {
            var request = URLRequest(url: url, timeoutInterval: 5)
            request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(WebTab.safariVersion) Safari/605.1.15",
                             forHTTPHeaderField: "User-Agent")
            request.setValue(Locale.preferredLanguages.prefix(3).joined(separator: ","), forHTTPHeaderField: "Accept-Language")
            guard let (data, response) = try? await session.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode ?? 200 < 400,
                  let text = String(data: data.prefix(1_500_000), encoding: .utf8) ?? String(data: data.prefix(1_500_000), encoding: .isoLatin1)
            else { return nil }
            return (text, response.url ?? url)
        }
        func read(_ html: String, _ base: URL) async -> String? {
            if let link = SearchSwitch.openSearchLink(inHTML: html, base: base), let (xml, _) = await get(link),
               let template = SearchSwitch.openSearchTemplate(fromXML: xml) { return template }
            return SearchSwitch.formTemplate(inHTML: html, base: base)
        }
        guard let start = URL(string: "https://\(host)\(path)"), let (html, base) = await get(start) else { return nil }
        if let template = await read(html, base) { return template }
        guard let region, let next = SearchSwitch.regionLink(inHTML: html, base: base, region: region, language: language),
              next != base, let (html2, base2) = await get(next) else { return nil }
        return await read(html2, base2)
    }
}

/// Runs a site's own search in a hidden page and reports the results page it lands on.
@MainActor
final class SearchSwitchProbe: NSObject, WKNavigationDelegate {
    private let window: NSWindow
    private let webView: WKWebView
    private var observation: NSKeyValueObservation?
    private var finish: ((URL?) -> Void)?

    /// The results page for `query` that `start` (a box-search address) leads to, or nil within `timeout`.
    static func results(from start: URL, query: String, timeout: TimeInterval = 20) async -> URL? {
        let probe = SearchSwitchProbe(job: start)
        return await probe.run(start, query: query, timeout: timeout)
    }

    private init(job: URL) {
        // Off screen, never shown or listed; in a window so the page runs at full speed.
        window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1280, height: 900),
                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior = [.transient, .ignoresCycle, .stationary]
        let configuration = WebTab.makeConfiguration()
        SearchSwitchComposer.giveJob(job, to: configuration)
        webView = WKWebView(frame: window.contentView!.bounds, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        window.contentView?.addSubview(webView)
    }

    private func run(_ start: URL, query: String, timeout: TimeInterval) async -> URL? {
        window.orderBack(nil)
        defer { observation = nil; webView.stopLoading(); window.orderOut(nil); window.close() }
        return await withCheckedContinuation { (done: CheckedContinuation<URL?, Never>) in
            var resumed = false
            finish = { url in
                guard !resumed else { return }
                resumed = true
                done.resume(returning: url)
            }
            observation = webView.observe(\.url) { [weak self] web, _ in
                Task { @MainActor [weak self] in
                    guard let url = web.url, url.fragment == nil || url.fragment?.isEmpty == true,
                          SearchSwitch.template(from: url.absoluteString, query: query) != nil else { return }
                    self?.finish?(url)
                }
            }
            var plain = URLComponents(url: start, resolvingAgainstBaseURL: false)
            plain?.fragment = nil
            webView.load(URLRequest(url: plain?.url ?? start))
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self?.finish?(nil)
            }
        }
    }
}

/// A slim strip above the page on a results page (the search engine's, or any site in the bar):
/// the same query on Google, YouTube, Amazon, Gemini and others, one click away. Click loads it in
/// this tab; ⌘-click opens it beside in the background, ⇧⌘-click goes there. Right-click a site,
/// or use the button at the end, to hide, move, add or remove sites.
struct SearchSwitchBar: View {
    @EnvironmentObject private var store: BrowserStore
    @ObservedObject private var sites = SearchSwitchSites.shared

    static let height: CGFloat = 34

    var body: some View {
        let match = Self.match(store)
        ZStack {
            if let match {
                SearchSwitchStrip(query: match.query, currentID: match.target.id, leadingRoom: leadingRoom)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.88), value: match != nil)
        .modifier(FadesIntoOverview())
    }


    /// The results page in front, if any. Floating things at the top of the page (the address
    /// island, find) move down by the bar's height while it shows.
    static func match(_ store: BrowserStore) -> (target: SearchSwitch.Target, query: String)? {
        if AppDock.shared.isFront || store.overviewShown { return nil }
        let shared = SearchSwitchSites.shared
        let url = store.map.activeTab?.url
        if let found = SearchSwitch.match(url, searchTemplate: store.map.settings.searchTemplate,
                                          sites: shared.sites + shared.learned) {
            return found
        }
        // A tab the bar sent to a chat (or a site that tidies its address): same site, same query.
        guard let id = store.map.activeTabID, let carried = shared.carried[id],
              let host = url?.host, let target = carried.target.host else { return nil }
        let bare = { (h: String) in h.lowercased().hasPrefix("www.") ? String(h.lowercased().dropFirst(4)) : h.lowercased() }
        return bare(host) == bare(target) ? (carried.target, carried.query) : nil
    }

    /// With no tab bar or sidebar, the strip is the top edge of the window: leave the window buttons room.
    private var leadingRoom: CGFloat {
        store.tabBarShown || store.sidebarShown ? 8 : TabBarStyle.trafficLightRoom
    }
}

private struct SearchSwitchStrip: View {
    @EnvironmentObject private var store: BrowserStore
    @ObservedObject private var sites = SearchSwitchSites.shared
    let query: String
    let currentID: String
    let leadingRoom: CGFloat
    @State private var editing = false
    @State private var finding = false
    @StateObject private var drag = SearchSwitchDrag()

    private var barSites: [SearchSwitch.Target] {
        SearchSwitch.bar(searchTemplate: store.map.settings.searchTemplate, sites: sites.sites)
    }

    var body: some View {
        // One row of glass chips, centred; it scrolls sideways when the window is too narrow for it.
        // The bare band around it moves the window, like a title bar.
        GeometryReader { geometry in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    Button { finding.toggle() } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .switchGlass(in: Circle(), tinted: false, shown: true)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Search “\(query)” on any site")
                    .popover(isPresented: $finding, arrowEdge: .bottom) {
                        SearchSwitchFinder(query: query) { url, newTab in
                            finding = false
                            open(url, newTab: newTab)
                        }
                    }
                    ForEach(barSites) { target in
                        SearchSwitchChip(target: target, current: target.id == currentID,
                                         action: { newTab in go(target, newTab: newTab) },
                                         edit: { editing = true })
                        // Drag sideways to reorder, far off the bar to remove (SearchSwitchDrag.swift).
                        .searchSwitchDraggable(target.id, drag: drag, enabled: target.id != "engine") {
                            HStack(spacing: 5) {
                                SiteIcon(template: target.template)
                                Text(target.name).font(.system(size: 11.5, weight: .medium))
                            }
                            .padding(.leading, 7)
                            .padding(.trailing, 10)
                        }
                    }
                    Button { editing.toggle() } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .switchGlass(in: Circle(), tinted: false, shown: editing)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Edit the sites in this bar")
                    .popover(isPresented: $editing, arrowEdge: .bottom) {
                        SearchSwitchEditor(query: query)
                    }
                }
                .fixedSize()
                .padding(.leading, leadingRoom)
                .padding(.trailing, 8)
                .frame(minWidth: geometry.size.width, alignment: .center)
                .frame(height: geometry.size.height)
                .searchSwitchDragSpace(drag, order: barSites.map(\.id).filter { $0 != "engine" })
            }
        }
        .frame(height: SearchSwitchBar.height)
        .background(WindowDragArea())
        .background(.bar)
    }

    private func go(_ target: SearchSwitch.Target, newTab: Bool) {
        guard let url = SearchSwitch.url(for: target, query: query) else { return }
        open(url, newTab: newTab, target: target)
    }

    private func open(_ url: URL, newTab: Bool, target: SearchSwitch.Target? = nil) {
        guard let current = store.map.activeTabID else { return }
        var tab: TabID? = current
        if newTab {
            store.openChild(of: current, url: url, activate: NSEvent.modifierFlags.contains(.shift))
            tab = store.map.trails.flatMap(\.tabs).last { $0.url == url && $0.id != current }?.id
        } else {
            store.activeWebTab?.load(url)
        }
        if let target, let tab { SearchSwitchSites.shared.carry(query, to: target, in: tab) }
    }
}

private struct SearchSwitchChip: View {
    let target: SearchSwitch.Target
    /// The site this results page is on: marked, and a click on it does nothing.
    let current: Bool
    let action: (_ newTab: Bool) -> Void
    let edit: () -> Void
    @State private var hovering = false

    var body: some View {
        Button {
            if SearchSwitchDrag.suppressesClick { return }
            if !current || NSEvent.modifierFlags.contains(.command) { action(NSEvent.modifierFlags.contains(.command)) }
        } label: {
            HStack(spacing: 5) {
                SiteIcon(template: target.template)
                Text(target.name)
                    .font(.system(size: 11.5, weight: current ? .semibold : .medium))
                    .foregroundStyle(hovering || current ? .primary : .secondary)
            }
            .padding(.leading, 7)
            .padding(.trailing, 10)
            .frame(height: 24)
            .switchGlass(in: Capsule(), tinted: current, shown: current || hovering)
            .contentShape(Capsule())
            .scaleEffect(hovering && !current ? 1.03 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.8), value: hovering)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Search \(target.name) for this (⌘-click: new tab, right-click: edit)")
        .contextMenu {
            Button("Open in New Tab") { action(true) }
            if target.id != "engine" {
                Divider()
                Button("Move Left") { SearchSwitchSites.shared.nudge(target.id, by: -1) }
                Button("Move Right") { SearchSwitchSites.shared.nudge(target.id, by: 1) }
                Button("Hide \(target.name)") { SearchSwitchSites.shared.setHidden(target.id, true) }
            }
            Divider()
            Button("Edit Sites…", action: edit)
        }
    }
}

private extension View {
    /// The chips' glass: system Liquid Glass on macOS 26 when built with its SDK, else a thin
    /// material capsule with a light rim. `tinted` marks the site you are on; `shown` false leaves
    /// the chip bare (just icon and name) until the pointer comes over it.
    @ViewBuilder
    func switchGlass<S: InsettableShape>(in shape: S, tinted: Bool, shown: Bool) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            if shown {
                self.glassEffect(tinted ? Glass.regular.tint(.accentColor.opacity(0.25)).interactive() : .regular.interactive(), in: shape)
            } else {
                self
            }
        } else {
            materialSwitchGlass(shape, tinted: tinted, shown: shown)
        }
        #else
        materialSwitchGlass(shape, tinted: tinted, shown: shown)
        #endif
    }

    private func materialSwitchGlass<S: InsettableShape>(_ shape: S, tinted: Bool, shown: Bool) -> some View {
        background(
            ZStack {
                shape.fill(.regularMaterial)
                if tinted { shape.fill(Color.accentColor.opacity(0.14)) }
                shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.35), .white.opacity(0.05)],
                                                  startPoint: .top, endPoint: .bottom), lineWidth: 0.75)
            }
            .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
            .opacity(shown ? 1 : 0)
        )
    }
}

private struct SiteIcon: View {
    @EnvironmentObject private var favicons: FaviconStore
    let template: String

    var body: some View {
        let host = URL(string: template.replacingOccurrences(of: "%s", with: "x"))?.host
        Group {
            if let icon = favicons.icon(for: host.flatMap { URL(string: "https://\($0)/") }) {
                Image(nsImage: icon).resizable().interpolation(.high)
            } else {
                Image(systemName: "magnifyingglass").resizable().scaledToFit().padding(1)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 13, height: 13)
    }
}

/// The magnifier's field: type any site ("ikea") and the query is searched there.
private struct SearchSwitchFinder: View {
    @EnvironmentObject private var store: BrowserStore
    @ObservedObject private var sites = SearchSwitchSites.shared
    let query: String
    let open: (URL, _ newTab: Bool) -> Void
    @State private var text = ""
    @State private var selected = 0
    @State private var working = false
    @FocusState private var focused: Bool

    private var matches: [SearchSwitch.Target] {
        SearchSwitch.suggestions(for: text, sites: sites.sites, learned: sites.learned)
    }

    /// The typed site as a host, when it is not one of the matches.
    private var typedHost: String? {
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty, let host = SearchSwitch.guessHost(text) else { return nil }
        return matches.contains { ($0.host ?? "").hasSuffix(host) } ? nil : host
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search “\(query)” on…", text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($focused)
                    .onSubmit { pick(selected, newTab: NSEvent.modifierFlags.contains(.command)) }
                    .modifier(ArrowKeys(up: { move(-1) }, down: { move(1) }))
                if working {
                    Text("Finding its search…").font(.system(size: 11)).foregroundStyle(.secondary)
                    ProgressView().controlSize(.small)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.06)))

            VStack(spacing: 1) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    Button { pick(index, newTab: NSEvent.modifierFlags.contains(.command)) } label: {
                        HStack(spacing: 8) {
                            if let site = row.site { SiteIcon(template: site.template) }
                            else { Image(systemName: "globe").frame(width: 13, height: 13).foregroundStyle(.secondary) }
                            Text(row.title).font(.system(size: 12.5, weight: .medium))
                            Spacer(minLength: 8)
                            Text(row.detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(index == selected ? Color.accentColor.opacity(0.18) : .clear))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            Text("Return searches there · ⌘Return in a new tab")
                .font(.system(size: 10.5)).foregroundStyle(.tertiary)
        }
        .padding(10)
        .frame(width: 320)
        .onAppear { DispatchQueue.main.async { focused = true } }
        .onChange(of: text) { _ in selected = 0 }
    }

    private struct Row { let site: SearchSwitch.Target?; let host: String?; let title: String; let detail: String }

    private var rows: [Row] {
        var list = matches.map { Row(site: $0, host: nil, title: $0.name, detail: $0.host ?? "") }
        if let host = typedHost {
            list.insert(Row(site: nil, host: host, title: SearchSwitch.suggestedName(for: "https://\(host)/"),
                            detail: host), at: matches.isEmpty ? 0 : min(1, list.count))
        }
        return list
    }

    private func move(_ step: Int) {
        guard !rows.isEmpty else { return }
        selected = (selected + step + rows.count) % rows.count
    }

    private func pick(_ index: Int, newTab: Bool) {
        guard rows.indices.contains(index), !working else { return }
        let row = rows[index]
        if let site = row.site, let url = SearchSwitch.url(for: site, query: query) {
            open(url, newTab)
            return
        }
        guard let host = row.host else { return }
        working = true
        Task { @MainActor in
            let url = await sites.destination(for: host, query: query, searchTemplate: store.map.settings.searchTemplate)
            working = false
            if let url { open(url, newTab) }
        }
    }
}

/// ↑ and ↓ in the finder's field move through the list (macOS 14 and later).
private struct ArrowKeys: ViewModifier {
    let up: () -> Void
    let down: () -> Void

    func body(content: Content) -> some View {
        if #available(macOS 14, *) {
            content
                .onKeyPress(.upArrow) { up(); return .handled }
                .onKeyPress(.downArrow) { down(); return .handled }
        } else {
            content
        }
    }
}

/// The list behind the bar's "…" button: show or hide, rename, re-address, drag to reorder,
/// remove, and add a site, either by its search address or by pasting one of its results pages.
private struct SearchSwitchEditor: View {
    @ObservedObject private var sites = SearchSwitchSites.shared
    let query: String
    @State private var newName = ""
    @State private var newAddress = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Search switch sites").font(.headline)
            List {
                ForEach($sites.sites) { $site in
                    HStack(spacing: 8) {
                        Toggle("", isOn: Binding(get: { !site.hidden }, set: { site.hidden = !$0 }))
                            .labelsHidden()
                            .toggleStyle(.checkbox)
                        SiteIcon(template: site.template)
                        TextField("Name", text: $site.name)
                            .textFieldStyle(.plain)
                            .frame(width: 92)
                        TextField("Search address with %s", text: $site.template)
                            .textFieldStyle(.plain)
                            .foregroundStyle(.secondary)
                            .font(.system(size: 11))
                        Button { sites.remove(site.id) } label: {
                            Image(systemName: "minus.circle").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Remove \(site.name)")
                    }
                }
                .onMove { sites.sites.move(fromOffsets: $0, toOffset: $1) }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .frame(height: 260)
            Text("Drag to reorder. Untick to hide a site without losing it.")
                .font(.caption).foregroundStyle(.secondary)

            Divider()
            Text("Add a site").font(.subheadline.weight(.semibold))
            HStack(spacing: 6) {
                TextField("Name", text: $newName).frame(width: 92)
                TextField("Paste its results page for “\(query)”, or an address with %s", text: $newAddress)
                    .onSubmit(add)
                Button("Add", action: add).disabled(newTemplate == nil)
            }
            .textFieldStyle(.roundedBorder)
            if !newAddress.isEmpty && newTemplate == nil {
                Text("Search “\(query)” on that site and paste the results page address here, or put %s where the words go.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Restore Defaults") { sites.restoreDefaults() }
                Spacer()
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 520)
    }

    private var newTemplate: String? { SearchSwitch.template(from: newAddress, query: query) }

    private func add() {
        guard let template = newTemplate else { return }
        let name = newName.trimmingCharacters(in: .whitespaces)
        sites.add(name: name.isEmpty ? SearchSwitch.suggestedName(for: template) : name, template: template)
        newName = ""
        newAddress = ""
    }
}

/// Types the query into a site that has no search address and sends it: Gemini's chat box
/// (`#tabmap-q=`), or any site's own search box (`#tabmap-find=`, going on to `tabmap-else` when
/// the page has none). The query arrives in the fragment, so it never reaches the server in a URL.
@MainActor
enum SearchSwitchComposer {
    private static let world = WKContentWorld.world(name: "tabmap-search-switch")
    private static let marker = "/*tabmap-search-switch*/"

    /// Hands the hidden search page its job on every page it loads (the fragment of `start`).
    static func giveJob(_ start: URL, to configuration: WKWebViewConfiguration) {
        guard let fragment = start.fragment, let data = try? JSONEncoder().encode(fragment),
              let literal = String(data: data, encoding: .utf8) else { return }
        configuration.userContentController.addUserScript(
            WKUserScript(source: "window.__tabmapFindJob = \(literal);", injectionTime: .atDocumentStart,
                         forMainFrameOnly: true, in: world))
    }

    static func install(in configuration: WKWebViewConfiguration) {
        let controller = configuration.userContentController
        guard !controller.userScripts.contains(where: { $0.source.hasPrefix(marker) }) else { return }
        controller.addUserScript(WKUserScript(source: marker + script, injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true, in: world))
    }

    private static let script = findScript + """
    (() => {
      const key = '#\(SearchSwitch.fragmentKey)=';
      if (!location.hash.startsWith(key)) return;
      if (['gemini.google.com'].indexOf(location.hostname) < 0) return;
      let text;
      try { text = decodeURIComponent(location.hash.slice(key.length)); } catch (_) { return; }
      history.replaceState(history.state, '', location.pathname + location.search);
      if (!text.trim()) return;
      const visible = e => { const r = e.getBoundingClientRect(); return r.width > 80 && r.height > 10; };
      const find = () => [...document.querySelectorAll(
        'rich-textarea [contenteditable="true"], .ql-editor[contenteditable="true"], [contenteditable="true"][role="textbox"], textarea')]
        .filter(visible)[0];
      const send = () => [...document.querySelectorAll('button[aria-label*="Send" i], button.send-button')]
        .find(b => !b.disabled && b.getAttribute('aria-disabled') !== 'true' && visible(b));
      let tries = 0;
      const timer = setInterval(() => {
        if (++tries > 60) return clearInterval(timer);
        const box = find();
        if (!box) return;
        clearInterval(timer);
        box.focus();
        if (box.tagName === 'TEXTAREA') {
          Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value').set.call(box, text);
          box.dispatchEvent(new Event('input', { bubbles: true }));
        } else {
          document.execCommand('insertText', false, text);
        }
        let waits = 0;
        const go = setInterval(() => {
          const b = send();
          if (b) { clearInterval(go); b.click(); }
          else if (++waits > 20) clearInterval(go);
        }, 150);
      }, 200);
    })();
    """

    private static let findScript = """
    (() => {
      const key = '#\(SearchSwitch.findKey)=';
      // The job comes in the fragment, or, in the hidden search page, from a script of its own
      // (redirects such as ikea.com → www.ikea.com drop the fragment).
      const job = window.__tabmapFindJob || '';
      if (!location.hash.startsWith(key) && !job) return;
      const hash = location.hash.startsWith(key) ? location.hash.slice(1) : job;
      const params = new URLSearchParams(hash.replace(/\\+/g, '%2B'));
      const region = params.get('\(SearchSwitch.regionKey)') || '';
      const lang = params.get('\(SearchSwitch.languageKey)') || '';
      const text = params.get('\(SearchSwitch.findKey)') || '';
      const fallback = params.get('\(SearchSwitch.elseKey)') || '';
      if (location.hash.startsWith(key)) history.replaceState(history.state, '', location.pathname + location.search);
      if (!text.trim()) return;
      const visible = e => { const r = e.getBoundingClientRect(); const s = getComputedStyle(e);
        return r.width > 30 && r.height > 10 && s.visibility !== 'hidden' && s.display !== 'none'; };
      const selectors = ['input[type="search"]', 'input[role="searchbox"]', 'input[role="combobox"]',
        'input[name="q"]', 'input[name="query"]', 'input[name="search"]', 'input[name="k"]', 'input[name="keyword"]',
        'input[name="keywords"]', 'input[name*="search" i]', 'input[id*="search" i]', 'input[placeholder*="search" i]',
        'input[aria-label*="search" i]', 'input[placeholder*="検索"]', 'input[aria-label*="検索"]'];
      const findBox = () => {
        for (const s of selectors) {
          // Not a store finder, country picker or address box.
          const box = [...document.querySelectorAll(s)].find(e => visible(e) && !e.disabled && !e.readOnly &&
            !/country|region|store|location|language|postal|zip|address|店舗|地域/i.test([e.id, e.name, e.placeholder, e.getAttribute('aria-label')].join(' ')));
          if (box) return box;
        }
        return null;
      };
      const opener = () => [...document.querySelectorAll('button, a, [role="button"]')].find(e => visible(e) &&
        /search|検索/i.test((e.getAttribute('aria-label') || '') + ' ' + (e.title || '') + ' ' + (e.textContent || '').trim().slice(0, 20)));
      let tries = 0, opened = false;
      const timer = setInterval(() => {
        tries++;
        const box = findBox();
        if (!box) {
          if (tries === 6 && region) {
            // A country picker: go to this country's part of the site, taking the search along.
            const r = region, l = lang || '';
            const fits = a => {
              let u; try { u = new URL(a.href, location.href); } catch (_) { return false; }
              const p = u.pathname.toLowerCase();
              const sameSite = u.hostname.replace(/^www\\./, '').endsWith(location.hostname.replace(/^www\\./, '').split('.').slice(-2).join('.'));
              return (sameSite && (p.startsWith('/' + r + '/' + l) || p.startsWith('/' + l + '-' + r) || p.startsWith('/' + r + '-' + l) || p === '/' + r || p.startsWith('/' + r + '/')))
                || u.hostname.endsWith('.' + r) || u.hostname.startsWith(r + '.');
            };
            const link = [...document.querySelectorAll('a[href]')].sort((a, b) =>
              (new URL(b.href, location.href).pathname.includes('/' + l) ? 1 : 0) - (new URL(a.href, location.href).pathname.includes('/' + l) ? 1 : 0)).find(fits);
            if (link) { clearInterval(timer); location.href = link.href.split('#')[0] + (job ? '' : '#' + hash); return; }
          }
          if (tries === 8 && !opened) { const o = opener(); if (o) { opened = true; o.click(); } }
          if (tries > 30) { clearInterval(timer); if (fallback) location.href = fallback; }
          return;
        }
        clearInterval(timer);
        box.focus();
        const before = location.href;
        Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(box, text);
        box.dispatchEvent(new Event('input', { bubbles: true }));
        box.dispatchEvent(new Event('change', { bubbles: true }));
        setTimeout(() => {
          const enter = type => box.dispatchEvent(new KeyboardEvent(type, { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true }));
          const down = enter('keydown'); enter('keypress'); enter('keyup');
          // Sites that ignore a scripted Enter still submit their form.
          setTimeout(() => {
            if (location.href === before && box.form && document.contains(box) && box.value === text) {
              try { box.form.requestSubmit ? box.form.requestSubmit() : box.form.submit(); } catch (_) {}
            }
          }, 600);
          // Still here after all that (a country picker's box, say): let the engine search the site.
          setTimeout(() => { if (location.href === before && fallback) location.href = fallback; }, 3500);
        }, 120);
      }, 200);
    })();
    """
}
