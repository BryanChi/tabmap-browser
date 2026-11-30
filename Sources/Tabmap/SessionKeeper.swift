import AppKit
import SwiftUI
import WebKit
import TabMapCore

/// Session restore and memory-pressure sleeping, app side.
///
/// - Keeps a small `session.json` beside `state.json`: whether Tabmap is running and when it was
///   last alive. A launch that finds `running: true` follows a crash, force quit or power loss.
/// - Saves each loaded page's WebKit session (history, scroll position, form state) every few
///   seconds while it is on screen and every minute otherwise, writing only what changed, and
///   everything at once when Tabmap goes to the background or the Mac goes to sleep.
/// - Listens for macOS memory pressure and asks the store to put pages to sleep sooner.
@MainActor
final class SessionKeeper {
    static let shared = SessionKeeper()

    /// The memory pressure macOS last reported. Drops back to normal a few minutes after the last warning.
    private(set) var pressure: MemoryPressure = .normal
    /// The previous run ended without quitting.
    private(set) var lastRunCrashed = false
    /// When the previous run was last known to be running.
    private(set) var lastAlive: Date?

    private struct Marker: Codable {
        var running: Bool
        var lastAlive: Date
    }

    private var markerURL: URL?
    private var pressureSource: DispatchSourceMemoryPressure?
    private var pressureReset: Task<Void, Never>?
    private var frontTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private weak var store: BrowserStore?

    /// How often the page on screen has its session saved.
    static let frontSaveInterval: TimeInterval = 10

    /// Reads how the last run ended, then marks this one as running.
    /// Call before the map is aged for the first time.
    func readLastRun(root: URL) {
        let url = root.appendingPathComponent("session.json")
        markerURL = url
        if let data = try? Data(contentsOf: url),
           let marker = try? JSONDecoder.iso.decode(Marker.self, from: data) {
            lastRunCrashed = marker.running
            lastAlive = marker.lastAlive
        }
        writeMarker(running: true)
    }

    func start(store: BrowserStore) {
        self.store = store
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical, .normal], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let event = source?.data else { return }
            MainActor.assumeIsolated { self?.pressureChanged(event) }
        }
        source.resume()
        pressureSource = source

        frontTimer = Timer.scheduledTimer(withTimeInterval: Self.frontSaveInterval, repeats: true) { _ in
            Task { @MainActor in BrowserStore.shared.saveOnScreenSessions() }
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in BrowserStore.shared.persistEverything() }
        })
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.willPowerOffNotification] {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in BrowserStore.shared.persistEverything() }
            })
        }
    }

    /// Called every minute by the store's sweep, so a crash loses at most a minute of "last alive".
    func heartbeat() { writeMarker(running: true) }

    /// Called from applicationWillTerminate, after everything else is saved.
    func cleanExit() { writeMarker(running: false) }

    private func writeMarker(running: Bool) {
        guard let markerURL else { return }
        let marker = Marker(running: running, lastAlive: Date())
        guard let data = try? JSONEncoder.iso.encode(marker) else { return }
        try? data.write(to: markerURL, options: .atomic)
    }

    private func pressureChanged(_ event: DispatchSource.MemoryPressureEvent) {
        let level: MemoryPressure = event.contains(.critical) ? .critical : event.contains(.warning) ? .warning : .normal
        pressureReset?.cancel()
        pressure = level
        guard level != .normal else { return }
        if UserDefaults.standard.object(forKey: Self.pressureSleepKey) as? Bool ?? true {
            store?.sleepForMemoryPressure()
        }
        // macOS does not always say when pressure is over; assume it is after five quiet minutes.
        pressureReset = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5 * 60 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.pressure = .normal
        }
    }

    /// Settings toggle: put background pages to sleep early when the Mac is short of memory.
    static let pressureSleepKey = "sleepUnderMemoryPressure"

    // MARK: What a page is doing

    /// Whether a page is busy with something that sleeping would lose: playing media (in any frame),
    /// a call using the camera or microphone, or text typed but not sent.
    static func activity(of webView: WKWebView) async -> PageActivity {
        var activity = PageActivity()
        activity.capturing = webView.cameraCaptureState != .none || webView.microphoneCaptureState != .none
        // Covers media in cross-origin frames too (an embedded YouTube player), which page script cannot see.
        activity.playingMedia = await webView.requestMediaPlaybackState() == .playing
        if activity.capturing || activity.playingMedia { return activity }
        let result = try? await webView.evaluateJavaScript(pageActivityScript) as? [String: Any]
        activity.playingMedia = (result?["media"] as? Bool) ?? false
        activity.unsentInput = (result?["typed"] as? Bool) ?? false
        return activity
    }

    /// Media still playing in the page, and text typed into a field that differs from what the page put there.
    /// Search boxes, passwords and hidden fields do not count.
    private static let pageActivityScript = """
    (function () {
      var media = Array.prototype.some.call(document.querySelectorAll('audio,video'), function (m) {
        return !m.paused && !m.ended && m.currentTime > 0;
      });
      var fields = document.querySelectorAll('textarea, input:not([type]), input[type=text], input[type=email], input[type=url], input[type=tel], input[type=number]');
      var typed = Array.prototype.some.call(fields, function (f) {
        return f.value && f.value !== f.defaultValue && !f.disabled && !f.readOnly;
      });
      var a = document.activeElement;
      if (!typed && a && a.isContentEditable && (a.textContent || '').trim().length > 0) typed = true;
      return { media: media, typed: typed };
    })()
    """
}

/// At most three session restores per tab a minute after its page crashes; past that, a plain
/// reload, so a saved state that crashes the page again cannot loop.
struct CrashRestoreGuard {
    private var restores: [TabID: [Date]] = [:]
    static let limit = 3
    static let window: TimeInterval = 60

    mutating func allow(_ id: TabID, now: Date = Date()) -> Bool {
        let recent = (restores[id] ?? []).filter { now.timeIntervalSince($0) < Self.window }
        guard recent.count < Self.limit else { restores[id] = recent; return false }
        restores[id] = recent + [now]
        return true
    }
}

/// "Tabmap didn't quit normally…": a capsule at the top of the window for a few seconds after launch.
struct RestoreNoticeView: View {
    @ObservedObject private var store = BrowserStore.shared

    var body: some View {
        ZStack(alignment: .top) {
            if let notice = store.restoreNotice {
                HStack(spacing: 7) {
                    Image(systemName: "arrow.counterclockwise")
                    Text(notice).font(.system(size: 12, weight: .medium))
                }
                .padding(.horizontal, 14)
                .frame(height: 30)
                .background(Capsule().fill(Color.black))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
                .foregroundColor(.white)
                .shadow(color: .black.opacity(0.3), radius: 12, y: 4)
                .padding(.top, 54)
                .transition(.opacity)
                .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: store.restoreNotice)
        .environment(\.colorScheme, .dark)
    }
}

private extension JSONDecoder {
    static let iso: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()
}

private extension JSONEncoder {
    static let iso: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()
}
