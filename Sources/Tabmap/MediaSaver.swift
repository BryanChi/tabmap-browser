import AppKit
import SwiftUI
import WebKit
import TabMapCore

/// Save Video or Audio (⌥⌘S, or the film button in the address island).
///
/// A script in its own world (pages can't see or break it) runs in every frame and reports the
/// page's <video> and <audio> elements, and media-looking requests the page makes (from resource
/// timing: .mp4, .mp3, .m3u8, .mpd and so on). The panel lists them, best first, and saves them
/// through the Downloads list:
///   - ordinary files (mp4, webm, mp3, m4a...) are downloaded as they are;
///   - HLS streams (.m3u8) that are on demand and not encrypted are fetched piece by piece and joined
///     into one file (.mp4 for fMP4 streams, .ts otherwise);
///   - DASH, streams fed to the player from script (blob:), live streams, and anything encrypted or
///     DRM-protected are listed with the reason they can't be saved. Nothing here gets around DRM.
///
/// Hooks elsewhere: `install(in:)` in WebTab.makeConfiguration, `MediaPanel()` in ContentView,
/// `MediaIslandButton()` in the island, a View menu item in TabmapApp, and own-job support plus
/// stream retry in DownloadStore.
@MainActor
final class MediaSaver: NSObject, ObservableObject, WKScriptMessageHandler {
    static let shared = MediaSaver()
    static let handlerName = "tabmapMediaSaver"
    private static let marker = "/*tabmap-media*/"
    let world = WKContentWorld.world(name: "TabmapMediaSaver")

    @Published var panelShown = false {
        didSet { if panelShown && !oldValue { refresh() } else if !panelShown { lastError = nil } }
    }
    /// Bumped whenever a page reports, so views showing the list redraw.
    @Published private(set) var revision = 0
    /// What reading each HLS playlist told us, by address.
    @Published private(set) var probes: [String: HLSProbe] = [:]
    /// Addresses saved from the panel, shown with a tick.
    @Published private(set) var saved: Set<String> = []
    /// Why the last save could not start.
    @Published private(set) var lastError: String?

    private struct PageMedia {
        weak var webView: WKWebView?
        var pageAddress: String
        var frames: [String: MediaFrameReport] = [:]
    }

    private var pages: [ObjectIdentifier: PageMedia] = [:]
    private var probing: Set<String> = []
    private var keyMonitor: Any?

    func install(in configuration: WKWebViewConfiguration) {
        let controller = configuration.userContentController
        // Configurations can share one controller (profiles, popups); adding a handler twice throws.
        guard !controller.userScripts.contains(where: { $0.source.hasPrefix(Self.marker) }) else { return }
        controller.addUserScript(WKUserScript(source: Self.marker + Self.script, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false, in: world))
        controller.removeScriptMessageHandler(forName: Self.handlerName, contentWorld: world)
        controller.add(self, contentWorld: world, name: Self.handlerName)
    }

    // MARK: Reports from pages

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.handlerName, let webView = message.webView,
              let report = MediaFrameReport(body: message.body) else { return }
        let key = ObjectIdentifier(webView)
        let address = Self.pageKey(webView.url)
        var page = pages[key] ?? PageMedia(webView: webView, pageAddress: address)
        // A new page (or a new address in a single-page app) starts a fresh list.
        if page.pageAddress != address { page = PageMedia(webView: webView, pageAddress: address) }
        page.frames[message.frameInfo.isMainFrame ? "" : report.frameURL] = report
        pages[key] = page
        pages = pages.filter { $0.value.webView != nil }
        revision &+= 1
        if panelShown, webView === frontWebView { probeStreams() }
    }

    private static func pageKey(_ url: URL?) -> String {
        guard let url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "" }
        parts.fragment = nil
        return parts.string ?? url.absoluteString
    }

    // MARK: What the views ask

    /// The page being looked at: a dock app in front, else whichever page in a split has focus,
    /// else the current tab's page.
    var frontWebView: WKWebView? {
        if AppDock.shared.isFront { return AppDock.shared.frontWebView }
        let tabView = BrowserStore.shared.activeWebTab?.webView
        var view = tabView?.window?.firstResponder as? NSView
        while let current = view {
            if let webView = current as? WKWebView { return webView }
            view = current.superview
        }
        return tabView
    }

    func items(for webView: WKWebView?) -> [MediaItem] {
        guard let webView, let page = pages[ObjectIdentifier(webView)],
              page.pageAddress == Self.pageKey(webView.url) else { return [] }
        // The page's own frame first, then its frames in a steady order.
        let frames = page.frames.sorted { $0.key < $1.key }.map(\.value)
        return MediaFinder.items(from: frames, probes: probes)
    }

    var frontItems: [MediaItem] { items(for: frontWebView) }

    // MARK: Panel

    func togglePanel() {
        if panelShown { panelShown = false } else { showPanel() }
    }

    func showPanel() {
        panelShown = true
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.panelShown, event.keyCode == 53,
                      !BrowserStore.shared.addressEditing, !FindController.shared.shown else { return event }
                self.panelShown = false
                return nil
            }
        }
    }

    /// Asks the page to report again now (its main frame; other frames report as their media changes),
    /// and reads any HLS playlists not read yet.
    func refresh() {
        frontWebView?.evaluateJavaScript("window.__tabmapMediaPing && window.__tabmapMediaPing()",
                                         in: nil, in: world) { _ in }
        probeStreams()
    }

    private func probeStreams() {
        guard let webView = frontWebView else { return }
        let streams = items(for: webView).filter { $0.delivery == .hls && $0.probe == nil && !probing.contains($0.address) }
        guard !streams.isEmpty else { return }
        for item in streams { probing.insert(item.address) }
        Task { @MainActor in
            let fetcher = await StreamFetcher.make(for: webView, referrer: streams.first.flatMap { URL(string: $0.frameURL) })
            for item in streams {
                guard let url = item.url else { continue }
                var probe = HLSProbe(failed: true)
                if let read = try? await fetcher.text(url), let playlist = HLSPlaylist.parse(read.0, base: read.1) {
                    probe = playlist.probe(base: read.1)
                }
                probes[item.address] = probe
                probing.remove(item.address)
            }
        }
    }

    // MARK: Saving

    func save(_ item: MediaItem) {
        lastError = nil
        guard let webView = frontWebView, let url = item.url, item.canSave else {
            NSSound.beep()
            return
        }
        let (tab, page) = Self.origin(of: webView)
        let title = Self.pageTitle(of: webView)
        switch item.delivery {
        case .hls:
            saveStream(url, referrer: URL(string: item.frameURL), title: title, from: webView, tab: tab, page: page)
        case .file:
            var request = URLRequest(url: url)
            // Many media hosts refuse requests that don't say which page they're for.
            if !item.frameURL.isEmpty { request.setValue(item.frameURL, forHTTPHeaderField: "Referer") }
            webView.startDownload(using: request) { download in
                Task { @MainActor in DownloadStore.shared.begin(download, tab: tab, page: page, nameAfter: title) }
            }
        case .dash, .blob, .protected, .unknown:
            NSSound.beep()
            return
        }
        saved.insert(item.address)
    }

    /// Saves an HLS stream: reads its playlist (the best variant that carries its own sound), refuses
    /// encrypted and live ones, then fetches every piece in order into one file in ~/Downloads.
    func saveStream(_ url: URL, referrer: URL?, title: String, from webView: WKWebView,
                    tab: TabID?, page: (url: URL?, title: String)?) {
        Task { @MainActor in
            let fetcher = await StreamFetcher.make(for: webView, referrer: referrer)
            let media: HLSPlaylist.Media
            do {
                media = try await fetcher.resolveMedia(url)
            } catch {
                fail(url, error)
                return
            }
            let stem = (url.lastPathComponent as NSString).deletingPathExtension
            let name = MediaFinder.filename(server: stem, pageTitle: title, fallbackExtension: media.fileExtension)
            let handle = JobHandle()
            let job = DownloadStore.shared.beginOwn(filename: name, source: url, tab: tab, page: page) {
                handle.task?.cancel()
            }
            let id = job.id, file = job.file
            handle.task = Task.detached(priority: .utility) {
                do {
                    try await fetcher.write(media, to: file) { fraction in
                        await MainActor.run { DownloadStore.shared.setOwnProgress(id, fraction) }
                    }
                    await MainActor.run { DownloadStore.shared.finishOwn(id) }
                } catch {
                    let cancelled = Task.isCancelled || error is CancellationError
                        || (error as? URLError)?.code == .cancelled
                    await MainActor.run { DownloadStore.shared.failOwn(id, cancelled: cancelled) }
                }
            }
        }
    }

    private func fail(_ url: URL, _ error: Error) {
        NSSound.beep()
        saved.remove(url.absoluteString)
        lastError = (error as? StreamError)?.message ?? "Couldn't read the stream: \(error.localizedDescription)"
        // Show the reason on the row too.
        var probe = probes[url.absoluteString] ?? HLSProbe()
        switch error as? StreamError {
        case .encrypted?: probe.encrypted = true
        case .live?: probe.live = true
        case .separateAudio?: probe.separateAudio = true
        default: probe.failed = true
        }
        probes[url.absoluteString] = probe
    }

    /// The map tab a page belongs to, or for a dock app, its page.
    private static func origin(of webView: WKWebView) -> (TabID?, (url: URL?, title: String)?) {
        if let tab = webView.navigationDelegate as? WebTab { return (tab.id, nil) }
        return (nil, (webView.url, webView.title ?? ""))
    }

    private static func pageTitle(of webView: WKWebView) -> String {
        webView.title ?? ""
    }

    // MARK: Page script

    /// Reports media elements and media-looking requests of a frame, a moment after they change.
    private static let script = #"""
    (function () {
      if (window.__tabmapMediaInstalled) return;
      window.__tabmapMediaInstalled = true;
      var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tabmapMediaSaver;
      if (!handler) return;
      var MEDIA = /\.(mp4|m4v|mov|webm|ogv|mkv|mp3|m4a|aac|wav|flac|ogg|oga|opus|weba|m3u8|m3u|mpd)(?:[?#]|$)/i;
      var PIECE = /\.(ts|m4s|m4f|cmfv|cmfa)(?:[?#]|$)|[\/_-](seg|segment|chunk|frag|fragment)[-_]?\d|[?&](range|bytestart|byterange)=/i;
      var network = [], seen = Object.create(null), keyed = new WeakSet(), timer = null, lastSent = '';

      function abs(u) { try { return new URL(u, document.baseURI).href; } catch (e) { return ''; } }

      function describe(el) {
        var sources = [], types = [];
        function add(u, type) {
          if (!u || sources.indexOf(u) >= 0) return;
          sources.push(u); types.push(type || '');
        }
        var list = el.querySelectorAll('source[src]');
        var current = el.currentSrc || '';
        var currentType = '';
        for (var i = 0; i < list.length; i++) {
          if (abs(list[i].getAttribute('src')) === current) currentType = list[i].type || '';
        }
        add(current, currentType);
        var src = el.getAttribute('src');
        if (src) add(abs(src), '');
        for (var j = 0; j < list.length; j++) add(abs(list[j].getAttribute('src')), list[j].type);
        if (!sources.length) return null; // a camera stream, or nothing loaded
        return {
          kind: el.tagName.toUpperCase() === 'AUDIO' ? 'audio' : 'video',
          sources: sources, types: types,
          playing: !el.paused && !el.ended && el.readyState > 2,
          duration: isFinite(el.duration) ? el.duration : 0,
          width: el.videoWidth || 0, height: el.videoHeight || 0,
          encrypted: keyed.has(el) || !!el.mediaKeys || !!el.webkitKeys,
          poster: el.poster || ''
        };
      }

      function send(force) {
        var found = document.querySelectorAll('video, audio'), elements = [];
        for (var i = 0; i < found.length; i++) { var d = describe(found[i]); if (d) elements.push(d); }
        if (!elements.length && !network.length && !force) return;
        var message = { frame: location.href, title: document.title || '', elements: elements, network: network };
        var text = JSON.stringify(message);
        if (text === lastSent && !force) return;
        lastSent = text;
        handler.postMessage(message);
      }

      function soon() {
        if (timer) return;
        timer = setTimeout(function () { timer = null; send(false); }, 500);
      }

      ['loadedmetadata', 'play', 'playing', 'pause', 'ended', 'emptied', 'durationchange',
       'encrypted', 'webkitneedkey'].forEach(function (type) {
        document.addEventListener(type, function (e) {
          if ((type === 'encrypted' || type === 'webkitneedkey') && e.target) keyed.add(e.target);
          soon();
        }, true);
      });

      function note(entry) {
        var u = entry.name, t = entry.initiatorType || '';
        if (!u || u.indexOf('http') !== 0 || seen[u]) return;
        if (!(MEDIA.test(u) || t === 'video' || t === 'audio') || PIECE.test(u)) return;
        seen[u] = 1;
        if (network.length >= 200) return;
        network.push({ url: u, initiator: t, size: entry.transferSize || entry.encodedBodySize || 0 });
        soon();
      }
      try {
        new PerformanceObserver(function (list) { list.getEntries().forEach(note); })
          .observe({ type: 'resource', buffered: true });
      } catch (e) {
        try { performance.getEntriesByType('resource').forEach(note); } catch (e2) {}
      }

      window.__tabmapMediaPing = function () { send(true); };
      document.addEventListener('DOMContentLoaded', soon);
      window.addEventListener('load', soon);
    })();
    """#
}

/// Holds a running stream job's task, so the Downloads list can stop it.
private final class JobHandle {
    var task: Task<Void, Never>?
}

// MARK: Fetching streams

enum StreamError: Error {
    case notPlaylist, encrypted, live, separateAudio, empty, http(Int)

    var message: String {
        switch self {
        case .notPlaylist: return "That address isn't a stream Tabmap can read."
        case .encrypted: return "This stream is encrypted, so it can't be saved."
        case .live: return "This is a live stream, so there's no whole file to save."
        case .separateAudio: return "This stream sends picture and sound separately, which Tabmap can't join yet."
        case .empty: return "The stream has no pieces to save."
        case .http(let code): return "The site refused the request (\(code))."
        }
    }
}

/// Fetches a stream's playlists and pieces as the page would: with the page's cookies, user agent and Referer.
struct StreamFetcher: @unchecked Sendable {
    let cookies: [HTTPCookie]
    let userAgent: String?
    let referrer: URL?
    let session: URLSession

    @MainActor
    static func make(for webView: WKWebView, referrer: URL?) async -> StreamFetcher {
        let cookies: [HTTPCookie] = await withCheckedContinuation { done in
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { done.resume(returning: $0) }
        }
        let agent = (try? await webView.evaluateJavaScript("navigator.userAgent")) as? String
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 30
        return StreamFetcher(cookies: cookies, userAgent: agent, referrer: referrer ?? webView.url,
                             session: URLSession(configuration: config))
    }

    private func request(_ url: URL, range: (Int, Int)? = nil) -> URLRequest {
        var request = URLRequest(url: url)
        if let userAgent { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        if let referrer {
            request.setValue(referrer.absoluteString, forHTTPHeaderField: "Referer")
            if let scheme = referrer.scheme, let host = referrer.host {
                let port = referrer.port.map { ":\($0)" } ?? ""
                request.setValue("\(scheme)://\(host)\(port)", forHTTPHeaderField: "Origin")
            }
        }
        if let cookie = Self.cookieHeader(cookies, for: url) { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        if let range, range.1 > 0 {
            request.setValue("bytes=\(range.0)-\(range.0 + range.1 - 1)", forHTTPHeaderField: "Range")
        }
        return request
    }

    /// The cookies a browser would send to `url`.
    static func cookieHeader(_ cookies: [HTTPCookie], for url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        let path = url.path.isEmpty ? "/" : url.path
        let secure = url.scheme?.lowercased() == "https"
        let now = Date()
        let matching = cookies.filter { cookie in
            var domain = cookie.domain.lowercased()
            let wholeDomain = domain.hasPrefix(".")
            if wholeDomain { domain.removeFirst() }
            guard host == domain || (wholeDomain && host.hasSuffix("." + domain)) else { return false }
            if let expires = cookie.expiresDate, expires < now { return false }
            if cookie.isSecure && !secure { return false }
            return path.hasPrefix(cookie.path.isEmpty ? "/" : cookie.path)
        }
        guard !matching.isEmpty else { return nil }
        return HTTPCookie.requestHeaderFields(with: matching)["Cookie"]
    }

    private func data(_ url: URL, range: (Int, Int)? = nil) async throws -> (Data, URL) {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                let (data, response) = try await session.data(for: request(url, range: range))
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    throw StreamError.http(http.statusCode)
                }
                return (data, response.url ?? url)
            } catch let error as StreamError {
                if case .http(let code) = error, code >= 500, attempt < 2 { attempt += 1; continue }
                throw error
            } catch {
                if (error as? URLError)?.code == .cancelled || error is CancellationError { throw error }
                guard attempt < 2 else { throw error }
                attempt += 1
                try await Task.sleep(nanoseconds: 600_000_000)
            }
        }
    }

    /// A playlist's text and its final address (after redirects), for resolving relative entries.
    func text(_ url: URL) async throws -> (String, URL) {
        let (data, final) = try await data(url)
        guard let text = String(data: data, encoding: .utf8) else { throw StreamError.notPlaylist }
        return (text, final)
    }

    /// The media playlist to save: the playlist itself, or the best variant of a master playlist
    /// that carries its own sound. Throws when the stream can't be saved.
    func resolveMedia(_ url: URL) async throws -> HLSPlaylist.Media {
        let (text, base) = try await text(url)
        guard let playlist = HLSPlaylist.parse(text, base: base) else { throw StreamError.notPlaylist }
        let media: HLSPlaylist.Media
        switch playlist {
        case .media(let m):
            media = m
        case .master(let variants, _):
            guard !variants.isEmpty else { throw StreamError.notPlaylist }
            guard let best = HLSPlaylist.bestMuxedVariant(variants) else { throw StreamError.separateAudio }
            let (variantText, variantBase) = try await self.text(best.url)
            guard case .media(let m)? = HLSPlaylist.parse(variantText, base: variantBase) else {
                throw StreamError.notPlaylist
            }
            media = m
        }
        if media.encrypted { throw StreamError.encrypted }
        if media.live { throw StreamError.live }
        if media.segments.isEmpty { throw StreamError.empty }
        return media
    }

    /// Fetches the header piece (if any) and every piece in order into `file`, a few at a time.
    func write(_ media: HLSPlaylist.Media, to file: URL,
               progress: @escaping @Sendable (Double) async -> Void) async throws {
        let pieces = (media.initSegment.map { [$0] } ?? []) + media.segments
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        let batch = 4
        var start = 0
        while start < pieces.count {
            try Task.checkCancellation()
            let end = min(start + batch, pieces.count)
            let fetched = try await withThrowingTaskGroup(of: (Int, Data).self) { group -> [Int: Data] in
                for index in start..<end {
                    let piece = pieces[index]
                    group.addTask {
                        let (data, _) = try await self.data(piece.url, range: piece.range)
                        return (index, data)
                    }
                }
                var result: [Int: Data] = [:]
                for try await (index, data) in group { result[index] = data }
                return result
            }
            for index in start..<end {
                guard let data = fetched[index] else { throw StreamError.empty }
                try handle.write(contentsOf: data)
            }
            start = end
            await progress(Double(start) / Double(pieces.count))
        }
    }
}

// MARK: Views

/// The film button in the address island; only there when the page has video or audio.
struct MediaIslandButton: View {
    @ObservedObject private var saver = MediaSaver.shared

    var body: some View {
        let items = saver.frontItems
        if !items.isEmpty {
            Button { saver.togglePanel() } label: {
                Image(systemName: items.contains(where: { $0.kind == .video }) ? "film" : "waveform")
                    .overlay(alignment: .topTrailing) {
                        if items.contains(where: \.playing) {
                            Circle().fill(Color.green).frame(width: 5, height: 5).offset(x: 3, y: -2)
                        }
                    }
            }
            .help("Save video or audio from this page (⌥⌘S)")
        }
    }
}

/// The list of video and audio on the current page, at the top right in the island style.
struct MediaPanel: View {
    @EnvironmentObject private var store: BrowserStore
    @ObservedObject private var saver = MediaSaver.shared
    @ObservedObject private var downloads = DownloadStore.shared
    @ObservedObject private var find = FindController.shared
    @ObservedObject private var dock = AppDock.shared

    private var visible: Bool { saver.panelShown && !store.overviewShown }

    private var topInset: CGFloat {
        var top: CGFloat = store.chromeExpanded ? 54 : 7
        if downloads.pillVisible { top += 38 }
        if find.shown { top += 40 }
        return top
    }

    var body: some View {
        let items = saver.frontItems
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "play.rectangle.on.rectangle").foregroundColor(.white.opacity(0.5))
                Text("Video and audio on this page")
                    .font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 0)
                Button { saver.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .help("Look again")
                Button { saver.panelShown = false } label: { Image(systemName: "xmark") }
                    .help("Close (Esc)")
            }
            .padding(.horizontal, 12)
            .frame(height: 34)

            Rectangle().fill(Color.white.opacity(0.1)).frame(height: 1)

            if items.isEmpty {
                Text("Nothing found yet. Start the video or sound playing, then look again.")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.55))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(12)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(items) { item in
                            MediaRow(item: item, saved: saver.saved.contains(item.address)) { saver.save(item) }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: min(CGFloat(items.count) * 52 + 8, 320))
            }

            if let error = saver.lastError {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundColor(Color(red: 1, green: 0.55, blue: 0.5))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
            }
        }
        .buttonStyle(.borderless)
        .font(.system(size: 12, weight: .medium))
        .foregroundColor(.white)
        .frame(width: 360)
        .background(Color.black)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
        .scaleEffect(visible ? 1 : 0.5, anchor: .topTrailing)
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
        .animation(.spring(response: 0.36, dampingFraction: 0.76), value: visible)
        .environment(\.colorScheme, .dark)
        .padding(.top, topInset)
        .padding(.trailing, 12)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .animation(.easeOut(duration: 0.18), value: topInset)
        // The list belongs to one page: moving to another closes it.
        .onChange(of: store.map.activeTabID) { _ in saver.panelShown = false }
        .onChange(of: dock.frontID) { _ in saver.panelShown = false }
    }
}

private struct MediaRow: View {
    let item: MediaItem
    let saved: Bool
    let onSave: () -> Void
    @State private var hovered = false

    private var name: String {
        if item.delivery == .blob { return item.kind == .video ? "Video player" : "Audio player" }
        guard let url = item.url else { return "Media" }
        let last = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
        return last.isEmpty || last == "/" ? (url.host ?? "Media") : last
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: item.kind == .video ? "film" : "waveform")
                .frame(width: 18)
                .foregroundColor(.white.opacity(0.7))
                .overlay(alignment: .topTrailing) {
                    if item.playing {
                        Circle().fill(Color.green).frame(width: 6, height: 6).offset(x: 2, y: -2)
                    }
                }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(name).lineLimit(1).truncationMode(.middle)
                    if !item.details.isEmpty {
                        Text(item.details)
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundColor(.white.opacity(0.5))
                            .lineLimit(1)
                            .layoutPriority(1)
                    }
                }
                Text(item.playing ? "Playing · \(item.note)" : item.note)
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(item.canSave ? 0.5 : 0.4))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if item.canSave {
                Button(action: onSave) {
                    Image(systemName: saved ? "checkmark.circle.fill" : "arrow.down.circle")
                        .font(.system(size: 16))
                        .foregroundColor(saved ? .green : .white)
                }
                .help(saved ? "Saving to Downloads (⌥⌘L to see it)" : "Save to Downloads")
            } else {
                Image(systemName: item.delivery == .protected ? "lock" : "nosign")
                    .font(.system(size: 13))
                    .foregroundColor(.white.opacity(0.35))
                    .help(item.note)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 48)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(hovered ? 0.07 : 0)).padding(.horizontal, 4))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Copy Address") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.address, forType: .string)
            }
            if item.canSave { Button("Save to Downloads", action: onSave) }
        }
    }
}
