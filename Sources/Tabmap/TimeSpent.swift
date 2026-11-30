import AppKit
import CoreGraphics
import TabMapCore

/// Counts how long the person actually looks at each tab, for the "Most time spent" row order.
/// Time counts while a tab is the page in front (the overview closed), the app is active, its
/// window is key and the person has not been idle for more than two minutes. The time is handed to
/// the map in chunks (`TabMap.addTimeSpent`): on tab switches, app or window focus changes, opening
/// the overview, and once a minute from the store's ageing timer, so the map is not re-sorted every second.
///
/// Hooks in BrowserStore: `install` in init, `commit()` at the top of `activate`, in `age()` and when
/// `overviewShown` changes.
@MainActor
final class TimeSpentTracker {
    static let shared = TimeSpentTracker()

    /// Input-free time beyond this does not count.
    private let idleLimit: TimeInterval = 120
    private var tab: TabID?
    private var since: Date?
    private var observers: [NSObjectProtocol] = []

    func install() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        let names: [Notification.Name] = [NSApplication.didBecomeActiveNotification,
                                          NSApplication.didResignActiveNotification,
                                          NSWindow.didBecomeKeyNotification,
                                          NSWindow.didResignKeyNotification]
        for name in names {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { TimeSpentTracker.shared.commit() }
            })
        }
        commit()
    }

    /// Hands the time collected so far to the map and starts counting again for whatever is in front now.
    func commit(now: Date = Date()) {
        // BrowserStore's init calls age() before install; touching `.shared` then would loop.
        guard !observers.isEmpty else { return }
        let store = BrowserStore.shared
        if let tab, let since {
            var seconds = now.timeIntervalSince(since)
            // Do not count the stretch the person has been away beyond the idle limit.
            let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState,
                                                               eventType: CGEventType(rawValue: ~0)!)
            if idle > idleLimit { seconds -= min(seconds, idle - idleLimit) }
            if seconds >= 1 {
                store.editMap { map in
                    map.addTimeSpent(seconds, to: tab)
                    return true
                }
            }
        }
        let window = store.window
        let viewing = NSApp.isActive && (window?.isKeyWindow ?? false) && !store.overviewShown
        tab = viewing ? store.map.activeTabID : nil
        since = viewing ? now : nil
    }
}
