import AppKit
import Combine
import SwiftUI
import WebKit
import TabMapCore

/// Which tabs are playing sound or video, and live pictures of those videos for the map.
///
/// - Sound comes from WebKit itself (the web view's `_isPlayingAudio`, the same signal Safari's
///   speaker icon uses), so it covers every way a page can make sound and ignores muted video.
/// - Video comes from a small script in its own world that watches play and pause in the page.
/// - While the overview (⌘E) is open, each tab with a playing video has its video's rectangle
///   snapshotted about 15 times a second, and its card shows those frames instead of the saved
///   thumbnail. A background tab's page is lent a spot in the window, out of sight, for the
///   snapshots; the stage takes it back as soon as it shows that tab.
///
/// Hooks elsewhere: `install(in:)` in WebTab's configuration, and the views at the bottom of
/// this file in `TabCard`.
@MainActor
final class MediaActivity: NSObject, ObservableObject, WKScriptMessageHandler {
    static let shared = MediaActivity()

    /// Tabs whose page is making sound right now.
    @Published private(set) var audible: Set<TabID> = []
    /// Tabs whose page has a visible video playing (not muted-out of view, not in picture in picture).
    @Published private(set) var playingVideo: Set<TabID> = []

    private var feeds: [TabID: LiveFeed] = [:]
    private var inFlight: Set<TabID> = []
    private var timer: Timer?
    private var overviewWatch: AnyCancellable?
    /// Holds background pages in the window while their videos are being snapshotted.
    private var parking: NSView?

    private static let world = WKContentWorld.world(name: "TabmapMedia")
    private static let handlerName = "tabmapMedia"
    private static let framesPerSecond = 15.0

    private override init() {
        super.init()
        // Pages are first set up while BrowserStore.shared is still being made, so follow the
        // overview a beat later rather than reaching for the store from inside its own start-up.
        Task { @MainActor [weak self] in self?.followOverview() }
    }

    private func followOverview() {
        guard overviewWatch == nil else { return }
        overviewWatch = BrowserStore.shared.$overviewShown
            .removeDuplicates()
            .sink { [weak self] shown in
                Task { @MainActor in shown ? self?.startLive() : self?.stopLive() }
            }
    }

    /// Adds the play/pause script and its message handler to a new page configuration.
    func install(in config: WKWebViewConfiguration) {
        let controller = config.userContentController
        controller.addUserScript(WKUserScript(source: Self.script, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true, in: Self.world))
        controller.add(self, contentWorld: Self.world, name: Self.handlerName)
    }

    /// Stops everything a page is playing, including a video in picture in picture or full screen.
    static func silence(_ webView: WKWebView) {
        webView.closeAllMediaPresentations {}
        webView.pauseAllMediaPlayback {}
        webView.setAllMediaPlaybackSuspended(true) {}
        // Belt and braces for players that restart themselves on pause.
        webView.evaluateJavaScript("document.querySelectorAll('video,audio').forEach(function(m){try{m.pause();m.removeAttribute('src');m.load()}catch(e){}})",
                                   completionHandler: nil)
    }

    /// The tab's page is gone: forget its sound and video state.
    func pageClosed(_ id: TabID) {
        audible.remove(id)
        playingVideo.remove(id)
        feeds[id]?.frame = nil
    }

    func feed(for id: TabID) -> LiveFeed {
        if let feed = feeds[id] { return feed }
        let feed = LiveFeed()
        feeds[id] = feed
        return feed
    }

    // MARK: Messages from pages

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let video = (message.body as? [String: Any])?["video"] as? Bool ?? false
        guard let webView = message.webView, let id = tabID(of: webView) else { return }
        watchSound(of: webView, id: id)
        set(&playingVideo, id, video)
        if timer != nil && !video { feeds[id]?.frame = nil }
    }

    private func tabID(of webView: WKWebView) -> TabID? {
        let store = BrowserStore.shared
        return store.loadedIDs.first { store.page(for: $0)?.webView === webView }
    }

    private func set(_ set: inout Set<TabID>, _ id: TabID, _ on: Bool) {
        if on, !set.contains(id) { set.insert(id) }
        if !on, set.contains(id) { set.remove(id) }
    }

    fileprivate func soundChanged(_ id: TabID, playing: Bool) {
        set(&audible, id, playing)
    }

    /// Starts following WebKit's "is playing audio" flag for this page, once per web view.
    private func watchSound(of webView: WKWebView, id: TabID) {
        guard objc_getAssociatedObject(webView, &SoundWatcher.key) == nil,
              webView.responds(to: NSSelectorFromString(SoundWatcher.keyPath)) else { return }
        let watcher = SoundWatcher(id: id, webView: webView)
        objc_setAssociatedObject(webView, &SoundWatcher.key, watcher, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    // MARK: Live video in the overview

    private func startLive() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1 / Self.framesPerSecond, repeats: true) { _ in
            Task { @MainActor in MediaActivity.shared.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }

    private func stopLive() {
        timer?.invalidate()
        timer = nil
        // Hand borrowed pages back; anything the stage already took is left where it is.
        if let parking {
            for view in parking.subviews { view.removeFromSuperview() }
            parking.removeFromSuperview()
            self.parking = nil
        }
        for feed in feeds.values where feed.frame != nil { feed.frame = nil }
    }

    private func tick() {
        let store = BrowserStore.shared
        for id in playingVideo where !inFlight.contains(id) {
            guard store.map.tab(id) != nil, let webView = store.page(for: id)?.webView else {
                playingVideo.remove(id)
                continue
            }
            if webView.window == nil { lend(webView) }
            guard webView.window != nil, webView.bounds.width > 10 else { continue }
            inFlight.insert(id)
            capture(id, from: webView)
        }
    }

    /// Puts a background page in the window, out of sight, so it keeps drawing and can be snapshotted.
    private func lend(_ webView: WKWebView) {
        guard let content = BrowserStore.shared.window?.contentView else { return }
        let size = content.bounds.size
        if parking == nil {
            let view = NSView(frame: CGRect(x: -size.width - 8000, y: 0, width: size.width, height: size.height))
            content.addSubview(view, positioned: .below, relativeTo: nil)
            parking = view
        }
        if webView.frame.width < 10 { webView.frame = CGRect(origin: .zero, size: size) }
        webView.setFrameOrigin(.zero)
        parking?.addSubview(webView)
    }

    private func capture(_ id: TabID, from webView: WKWebView) {
        Task { @MainActor in
            defer { inFlight.remove(id) }
            guard let r = try? await webView.evaluateJavaScript("window.__tabmapMedia && window.__tabmapMedia.rect()",
                                                                in: nil, contentWorld: Self.world) as? [Double],
                  r.count == 4 else {
                return
            }
            let zoom = max(webView.pageZoom * webView.magnification, 0.01)
            let rect = CGRect(x: r[0] * zoom, y: r[1] * zoom, width: r[2] * zoom, height: r[3] * zoom)
                .intersection(webView.bounds)
            guard rect.width > 20, rect.height > 20, timer != nil else { return }
            let config = WKSnapshotConfiguration()
            config.rect = rect
            config.afterScreenUpdates = false
            // Enough pixels to fill the card (208 × 130) at 2x, whichever way the video is cropped.
            config.snapshotWidth = NSNumber(value: Double(max(TabCardMetrics.width,
                                                              TabCardMetrics.height * rect.width / rect.height)))
            guard let image = try? await webView.takeSnapshot(configuration: config),
                  timer != nil, playingVideo.contains(id) else { return }
            feed(for: id).frame = image
        }
    }

    // MARK: Page script

    /// Reports `{video: Bool}` when playback changes, and exposes `rect()`: the visible part of the
    /// largest playing video's picture (letterboxing trimmed), in viewport CSS pixels.
    private static let script = """
    (function () {
      if (window.__tabmapMedia) return;
      const playing = (v) => !v.paused && !v.ended && v.readyState > 2;
      const elsewhere = (v) => document.pictureInPictureElement === v
        || v.webkitPresentationMode === 'picture-in-picture';
      function picture(v) {
        const r = v.getBoundingClientRect();
        let x = r.left, y = r.top, w = r.width, h = r.height;
        const fit = getComputedStyle(v).objectFit;
        if ((fit === 'contain' || fit === 'scale-down' || fit === '') && v.videoWidth && v.videoHeight) {
          const s = Math.min(w / v.videoWidth, h / v.videoHeight);
          const cw = v.videoWidth * s, ch = v.videoHeight * s;
          x += (w - cw) / 2; y += (h - ch) / 2; w = cw; h = ch;
        }
        const left = Math.max(x, 0), top = Math.max(y, 0);
        const right = Math.min(x + w, innerWidth), bottom = Math.min(y + h, innerHeight);
        return [left, top, right - left, bottom - top];
      }
      function rect() {
        let best = null, bestArea = 0;
        for (const v of document.querySelectorAll('video')) {
          if (!playing(v) || elsewhere(v)) continue;
          const p = picture(v);
          if (p[2] < 160 || p[3] < 90) continue;
          if (p[2] * p[3] > bestArea) { bestArea = p[2] * p[3]; best = p; }
        }
        return best;
      }
      window.__tabmapMedia = { rect: rect };
      let last = null, pending = 0;
      function report() {
        pending = 0;
        const video = rect() !== null;
        if (video === last) return;
        last = video;
        try { window.webkit.messageHandlers.tabmapMedia.postMessage({ video: video }); } catch (e) {}
      }
      function soon() { if (!pending) pending = setTimeout(report, 250); }
      for (const type of ['play', 'playing', 'pause', 'ended', 'emptied', 'loadedmetadata',
                          'webkitpresentationmodechanged', 'enterpictureinpicture', 'leavepictureinpicture']) {
        document.addEventListener(type, soon, true);
      }
      // Videos scrolled into or out of view, or resized by the page's own player.
      addEventListener('scroll', soon, { passive: true, capture: true });
      addEventListener('resize', soon);
      // First word from the page, so Swift starts following its sound right away.
      try { window.webkit.messageHandlers.tabmapMedia.postMessage({ video: false }); } catch (e) {}
      last = false;
    })();
    """
}

/// The latest live frame of one tab's video.
@MainActor
final class LiveFeed: ObservableObject {
    @Published var frame: NSImage?
}

/// Follows a web view's private `_isPlayingAudio` flag. Lives as long as the web view
/// (it is attached to it), so it never outlives the object it observes.
private final class SoundWatcher: NSObject {
    static var key: UInt8 = 0
    static let keyPath = "_isPlayingAudio"
    let id: TabID

    init(id: TabID, webView: WKWebView) {
        self.id = id
        super.init()
        webView.addObserver(self, forKeyPath: Self.keyPath, options: [.initial, .new], context: nil)
    }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        let playing = (change?[.newKey] as? Bool) ?? false
        let id = self.id
        Task { @MainActor in MediaActivity.shared.soundChanged(id, playing: playing) }
    }
}

// MARK: Card views

enum TabCardMetrics {
    static let width: CGFloat = 208
    static let height: CGFloat = 130
}

/// The tab's playing video, live, filling the card's picture. Draws nothing when there is no frame.
struct LiveVideoLayer: View {
    @ObservedObject var feed: LiveFeed

    init(tabID: TabID) {
        feed = MediaActivity.shared.feed(for: tabID)
    }

    var body: some View {
        if let frame = feed.frame {
            Image(nsImage: frame)
                .resizable()
                .interpolation(.medium)
                .aspectRatio(contentMode: .fill)
                .frame(width: TabCardMetrics.width, height: TabCardMetrics.height)
                .clipped()
                .transition(.opacity.animation(.easeOut(duration: 0.2)))
        }
    }
}

/// A soft white halo that breathes around a card while its tab makes sound.
struct SoundGlow: ViewModifier {
    let tabID: TabID
    let enabled: Bool
    @ObservedObject private var media = MediaActivity.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if enabled && media.audible.contains(tabID) {
            TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                // Two slow waves, so the breathing never feels mechanical.
                let level = reduceMotion ? 0.5 : 0.5 + 0.32 * sin(t * 2.1) + 0.18 * sin(t * 3.7 + 1)
                content
                    .shadow(color: .white.opacity(0.10 + 0.22 * level), radius: 6 + 8 * level)
            }
        } else {
            content
        }
    }
}

/// Four thin bars that dance while the tab makes sound; sits at the end of the card's title line.
struct SoundBars: View {
    let tabID: TabID
    let enabled: Bool
    @ObservedObject private var media = MediaActivity.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let speeds: [Double] = [7.3, 9.1, 5.9, 8.2]
    private static let phases: [Double] = [0, 1.7, 3.1, 4.6]

    var body: some View {
        if enabled && media.audible.contains(tabID) {
            TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                HStack(alignment: .bottom, spacing: 1.5) {
                    ForEach(0..<4, id: \.self) { i in
                        Capsule()
                            .fill(Color.primary.opacity(0.85))
                            .frame(width: 2, height: height(i, t))
                    }
                }
                .frame(height: 10, alignment: .bottom)
            }
            .help("Playing sound")
            .transition(.opacity)
        }
    }

    private func height(_ i: Int, _ t: Double) -> CGFloat {
        if reduceMotion { return [5, 8, 6, 7][i] }
        let a = abs(sin(t * Self.speeds[i] + Self.phases[i]))
        let b = abs(sin(t * Self.speeds[i] * 0.43 + Self.phases[i] * 2))
        return 2.5 + 7.5 * CGFloat(0.65 * a + 0.35 * b)
    }
}
