import Foundation

// Sleeping tabs and session restore: the pure rules. App side is in SessionKeeper.swift.

/// How hard macOS is asking for memory back.
public enum MemoryPressure: Int, Codable, Sendable, Comparable {
    case normal, warning, critical
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// What a loaded page is doing that would be lost if it were put to sleep.
public struct PageActivity: Equatable, Sendable {
    /// Audio or video is playing, in the page or any frame of it.
    public var playingMedia: Bool
    /// The page is using the camera, the microphone or the screen (a call).
    public var capturing: Bool
    /// Text typed into a field that has not been sent yet.
    public var unsentInput: Bool

    public init(playingMedia: Bool = false, capturing: Bool = false, unsentInput: Bool = false) {
        self.playingMedia = playingMedia
        self.capturing = capturing
        self.unsentInput = unsentInput
    }

    /// A page doing any of these stays awake, whatever the memory pressure: losing a call,
    /// the music or a half-written message is worse than a slower Mac.
    public var maySleep: Bool { !playingMedia && !capturing && !unsentInput }
}

extension TabMap {
    /// Pages to unload now, with memory pressure on top of `tabsToSleep(loaded:now:)`:
    /// under a warning only the few most recently used background pages stay loaded,
    /// under critical pressure none do. What is on screen is never returned.
    public func tabsToSleep(loaded: [TabID], now: Date, pressure: MemoryPressure) -> [TabID] {
        var result = tabsToSleep(loaded: loaded, now: now)
        guard pressure != .normal else { return result }
        let keep = pressure == .critical ? 0 : Self.pagesKeptUnderPressure(settings.maxLoadedTabs)
        let shown = Set(onScreen)
        let already = Set(result)
        let rest = loaded.compactMap { tab($0) }
            .filter { !shown.contains($0.id) && $0.id != activeTabID && !already.contains($0.id) }
            .sorted { $0.lastAccessedAt > $1.lastAccessedAt }
        result.append(contentsOf: rest.dropFirst(keep).map(\.id))
        return result
    }

    /// Background pages kept loaded while macOS warns about memory: a quarter of the usual limit.
    public static func pagesKeptUnderPressure(_ maxLoaded: Int) -> Int { Swift.max(1, maxLoaded / 4) }

    /// Every loaded background page: "Sleep Background Tabs". Never what is on screen.
    public func backgroundTabs(loaded: [TabID]) -> [TabID] {
        let shown = Set(onScreen)
        return loaded.filter { !shown.contains($0) && $0 != activeTabID }
    }
}

extension TabMap {
    /// Gaps shorter than this (a quick relaunch) are not worth adjusting for.
    public static let downtimeIgnoredBelow: TimeInterval = 5 * 60

    /// Time Tabmap was not running does not count towards sleeping or closing tabs: after a
    /// weekend away the map comes back as it was left, instead of every tab closing on launch.
    /// Moves the last use of every open tab forward by the gap between `lastAlive` and `now`.
    /// Returns whether anything changed.
    @discardableResult
    public mutating func skipDowntime(lastAlive: Date, now: Date) -> Bool {
        let gap = now.timeIntervalSince(lastAlive)
        guard gap >= Self.downtimeIgnoredBelow else { return false }
        var changed = false
        for t in trails.indices {
            for i in trails[t].tabs.indices where !trails[t].tabs[i].isClosed {
                let moved = trails[t].tabs[i].lastAccessedAt.addingTimeInterval(gap)
                trails[t].tabs[i].lastAccessedAt = min(moved, now)
                changed = true
            }
        }
        return changed
    }
}

/// Rolling copies of the map file, so a damaged or emptied state.json can be recovered.
public enum StateBackups {
    /// A new backup is written at most this often.
    public static let interval: TimeInterval = 10 * 60
    /// The most recent backups kept, whatever their age.
    public static let recentKept = 6
    /// Beyond those, one backup per day is kept for this many days.
    public static let dailyDays = 7

    /// Whether to write a backup now, given when the last one was written.
    public static func isDue(last: Date?, now: Date) -> Bool {
        guard let last else { return true }
        return now.timeIntervalSince(last) >= interval
    }

    /// Which backups to delete: keeps the newest `recentKept`, then the newest one of each
    /// calendar day for `dailyDays` days back from `now`, and drops the rest.
    public static func toDelete(_ dates: [Date], now: Date, calendar: Calendar = .current) -> [Date] {
        let sorted = dates.sorted(by: >)
        let recent = sorted.prefix(recentKept)
        var keep = Set(recent)
        // Days the recent ones already cover need no extra daily copy.
        var days = Set(recent.map { calendar.dateComponents([.year, .month, .day], from: $0) })
        for date in sorted.dropFirst(recentKept) {
            guard now.timeIntervalSince(date) < Double(dailyDays) * 86400 else { continue }
            let day = calendar.dateComponents([.year, .month, .day], from: date)
            if days.insert(day).inserted { keep.insert(date) }
        }
        return sorted.filter { !keep.contains($0) }
    }

    /// The file name for a backup taken at `date`, and back.
    public static func fileName(for date: Date) -> String {
        "state-\(Int(date.timeIntervalSince1970)).json"
    }

    public static func date(fromFileName name: String) -> Date? {
        guard name.hasPrefix("state-"), name.hasSuffix(".json") else { return nil }
        let digits = name.dropFirst("state-".count).dropLast(".json".count)
        guard let seconds = TimeInterval(digits) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
}
