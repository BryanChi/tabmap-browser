import AppKit
import SwiftUI
import WebKit
import TabMapCore

// Muting a tab, and the speaker button that shows on tabs that play sound or are muted.
//
// - Sound: MediaActivity already follows WebKit's private `_isPlayingAudio` for every page
//   (`MediaActivity.shared.audible`); this file reads that rather than watching it twice.
// - Mute: WebKit's private `_setPageMuted:` with the audio bit, the same switch Safari's speaker
//   button uses. It mutes everything the page plays, now and later. Where that call is missing,
//   a script mutes the page's audio and video elements instead, and any that start playing later.
// - Muted tabs live in `BrowserStore.mutedTabs` (not saved across launches). A page made again for
//   a muted tab (woken from sleep, reopened) is muted again in `TabAudio.prepare`, and the mute is
//   re-applied whenever a page navigates.
//
// Hooks elsewhere: `TabAudio.prepare(_:)` in WebTab.init, `DevTools.prepare(_:)` in
// WebTab.makeConfiguration, `TabSoundButton` in TabCard and TabBarItem, menu items in TabmapApp.

@MainActor
enum TabAudio {
    /// WKMediaMutedState's audio bit.
    private static let audioMuted: UInt = 1

    /// Sets up a newly made page: inspectable, and muted if its tab is.
    static func prepare(_ page: WebTab) {
        DevTools.makeInspectable(page.webView)
        let id = page.id
        // A page made for a tab that was muted stays muted; and stays so as it navigates
        // (a new web content process can start without the old mute).
        let watcher = NavigationWatcher(page.webView) { webView in
            if BrowserStore.shared.mutedTabs.contains(id) { apply(true, to: webView) }
        }
        objc_setAssociatedObject(page.webView, &NavigationWatcher.key, watcher, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        // Not from inside BrowserStore's own start-up (it makes pages): look a beat later.
        Task { @MainActor in
            if BrowserStore.shared.mutedTabs.contains(id) { apply(true, to: page.webView) }
        }
    }

    static func apply(_ muted: Bool, to webView: WKWebView) {
        let selector = NSSelectorFromString("_setPageMuted:")
        if webView.responds(to: selector), let method = class_getInstanceMethod(type(of: webView), selector) {
            typealias SetMuted = @convention(c) (AnyObject, Selector, UInt) -> Void
            let call = unsafeBitCast(method_getImplementation(method), to: SetMuted.self)
            call(webView, selector, muted ? audioMuted : 0)
        } else {
            webView.evaluateJavaScript(script(muted: muted), in: nil, in: .defaultClient, completionHandler: nil)
        }
    }

    /// The fallback: mutes every audio/video element, and any that start playing later. Unmuting only
    /// unmutes what this muted, so a video the page itself muted stays muted.
    private static func script(muted: Bool) -> String {
        """
        (function (on) {
          window.__tabmapMuted = on;
          const set = (m) => {
            if (on) { if (!m.muted) { m.muted = true; m.dataset.tabmapMuted = '1'; } }
            else if (m.dataset.tabmapMuted) { m.muted = false; delete m.dataset.tabmapMuted; }
          };
          document.querySelectorAll('audio,video').forEach(set);
          if (!window.__tabmapMuteListener) {
            window.__tabmapMuteListener = true;
            document.addEventListener('play', (e) => {
              const m = e.target;
              if (window.__tabmapMuted && (m instanceof HTMLMediaElement)) set(m);
            }, true);
          }
        })(\(muted ? "true" : "false"));
        """
    }
}

/// Calls back after each navigation commits (the page's URL changes, or a load finishes).
@MainActor
private final class NavigationWatcher: NSObject {
    static var key: UInt8 = 0
    private weak var webView: WKWebView?
    private let changed: @MainActor (WKWebView) -> Void
    private var observations: [NSKeyValueObservation] = []

    init(_ webView: WKWebView, _ changed: @escaping @MainActor (WKWebView) -> Void) {
        self.webView = webView
        self.changed = changed
        super.init()
        observations = [
            webView.observe(\.url) { [weak self] _, _ in Task { @MainActor [weak self] in self?.fire() } },
            webView.observe(\.isLoading) { [weak self] _, _ in Task { @MainActor [weak self] in self?.fire() } },
        ]
    }

    private func fire() {
        if let webView { changed(webView) }
    }
}

extension BrowserStore {
    func isMuted(_ id: TabID) -> Bool { mutedTabs.contains(id) }

    /// Whether the tab's page is making sound right now (WebKit's own flag; see MediaActivity).
    func isPlayingAudio(_ id: TabID) -> Bool { MediaActivity.shared.audible.contains(id) }

    func toggleMute(_ id: TabID) {
        let muted = !mutedTabs.contains(id)
        if muted { mutedTabs.insert(id) } else { mutedTabs.remove(id) }
        if let page = page(for: id) { TabAudio.apply(muted, to: page.webView) }
    }

    func toggleMuteCurrentTab() {
        guard let id = map.activeTabID else { NSSound.beep(); return }
        toggleMute(id)
    }

    var currentTabMuted: Bool { map.activeTabID.map(mutedTabs.contains) ?? false }
}

extension WebTab {
    /// Whether this page is making sound right now (WebKit's private `_isPlayingAudio`, followed
    /// by MediaActivity). Views that show it observe `MediaActivity.shared`.
    var isPlayingAudio: Bool { MediaActivity.shared.audible.contains(id) }
}

// MARK: Speaker button

/// A small speaker on a tab that is playing sound (click to mute) or is muted (click to unmute).
/// Draws nothing for a silent, unmuted tab. Being a button, its click never reaches the tab's own
/// tap handler, so it doesn't select the tab.
struct TabSoundButton: View {
    @EnvironmentObject private var store: BrowserStore
    @ObservedObject private var media = MediaActivity.shared
    let tabID: TabID
    var size: CGFloat = 10
    /// Draws a round glass chip behind the speaker (for use over a thumbnail).
    var chip = false
    @State private var hovered = false

    var body: some View {
        let muted = store.mutedTabs.contains(tabID)
        if muted || media.audible.contains(tabID) {
            Button { store.toggleMute(tabID) } label: {
                Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: size, weight: .semibold))
                    .foregroundColor(muted ? .secondary : .primary.opacity(hovered ? 1 : 0.8))
                    .frame(width: size + 8, height: size + 8)
                    .background { if hovered && !chip { Circle().fill(Color.primary.opacity(0.1)) } }
                    .modifier(GlassChip(on: chip))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 }
            .help(muted ? "Unmute Tab" : "Mute Tab")
            .accessibilityLabel(muted ? "Unmute Tab" : "Mute Tab")
            .transition(.opacity)
        }
    }
}

/// The trailing end of a titled tab-bar tab: the speaker when there is one, else `balance` points
/// of empty space (which keeps a centred title in the middle of the tab).
struct TabBarSoundSlot: View {
    let tabID: TabID
    let balance: CGFloat

    var body: some View {
        ZStack {
            Color.clear.frame(width: balance, height: 1)
            TabSoundButton(tabID: tabID, size: 9)
        }
    }
}

/// The map's round glass behind the speaker when it sits over a thumbnail.
private struct GlassChip: ViewModifier {
    let on: Bool

    func body(content: Content) -> some View {
        if on {
            content
                .mapGlass(in: Circle(), interactive: true, lifted: false)
                .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
        } else {
            content
        }
    }
}

/// "Mute Tab" / "Unmute Tab" for a tab's context menu; only shown when there is something to mute.
struct MuteMenuItem: View {
    @EnvironmentObject private var store: BrowserStore
    let tabID: TabID

    var body: some View {
        if store.mutedTabs.contains(tabID) {
            Button("Unmute Tab") { store.toggleMute(tabID) }
        } else if store.isLoaded(tabID) {
            Button("Mute Tab") { store.toggleMute(tabID) }
        }
    }
}

// MARK: Develop menu

/// The Web Inspector for pages: every page is inspectable (Safari's Develop menu can attach to it,
/// right-click offers Inspect Element), and the Develop menu opens the inspector on the current page.
/// Opening it uses WebKit's private `_inspector` object (`show`, `showConsole`).
@MainActor
enum DevTools {
    /// Turns on Inspect Element in the right-click menu. Must be set on the configuration.
    static func prepare(_ config: WKWebViewConfiguration) {
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")
    }

    static func makeInspectable(_ webView: WKWebView) {
        if #available(macOS 13.3, *) { webView.isInspectable = true }
    }

    static func showInspector(console: Bool = false) {
        guard let webView = BrowserStore.shared.frontWebView else { NSSound.beep(); return }
        makeInspectable(webView)
        let getter = NSSelectorFromString("_inspector")
        guard webView.responds(to: getter),
              let inspector = webView.perform(getter)?.takeUnretainedValue() as? NSObject else {
            NSSound.beep()
            return
        }
        let show = NSSelectorFromString(console ? "showConsole" : "show")
        guard inspector.responds(to: show) else { NSSound.beep(); return }
        inspector.perform(show)
    }

    static func reloadIgnoringCache() {
        guard let webView = BrowserStore.shared.frontWebView else { NSSound.beep(); return }
        webView.reloadFromOrigin()
    }
}

/// The app's Develop menu.
struct DevelopMenuItems: View {
    var body: some View {
        Button("Show Web Inspector") { DevTools.showInspector() }
            .shortcut(.webInspector)
        Button("Show JavaScript Console") { DevTools.showInspector(console: true) }
            .shortcut(.javaScriptConsole)
        Divider()
        Button("Reload Page Ignoring Cache") { DevTools.reloadIgnoringCache() }
            .shortcut(.reloadIgnoringCache)
    }
}
