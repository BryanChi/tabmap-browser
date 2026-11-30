import Foundation

// The closed-rows history. The map's closed section (below the horizon) only keeps closed rows
// worth seeing there: rows with two or more pages that were closed recently. Everything else that
// is closed lives in the history instead, which the map draws below its closed section, by day:
//   closed rows with a single page, always
//   closed rows the person deleted from the closed section
//   closed rows left unused for `MapSettings.historyAfter`
// A row in the history is still an ordinary closed row in `trails`, so reopening any of its tabs
// brings it straight back, and the usual `purgeAfter` still forgets it in the end.

extension Trail {
    /// When the row's last tab closed. Nil while any tab is open.
    public var closedAt: Date? {
        hasOpenTabs ? nil : tabs.compactMap(\.closedAt).max()
    }

    /// The row is closed and belongs in the closed-rows history rather than the map.
    public var isInHistory: Bool {
        guard !hasOpenTabs else { return false }
        if pageTabs.count < 2 { return true }
        guard let historyAt else { return false }
        // Reopened and closed again since it was moved: it is a freshly closed row again.
        return historyAt >= (closedAt ?? .distantPast)
    }

    /// When the row left the map: when it was moved to the history, or when it closed.
    public var leftMapAt: Date {
        max(isInHistory ? (historyAt ?? .distantPast) : .distantPast, closedAt ?? .distantPast)
    }

    /// The last time the closed row was used or closed, whichever is later.
    var lastTouched: Date {
        max(recency, closedAt ?? .distantPast)
    }
}

extension TabMap {
    /// Rows in the closed-rows history, the one that left the map most recently first.
    /// `query` keeps rows with a matching name or summary, or with any matching tab (whole rows are kept).
    public func historyRows(matching query: String = "") -> [Trail] {
        let hasQuery = !TextMatch.words(query).isEmpty
        return trails
            .filter(\.isInHistory)
            .filter { !hasQuery || $0.labelMatches(query) || $0.tabs.contains { $0.matches(query) } }
            .sorted {
                if $0.leftMapAt != $1.leftMapAt { return $0.leftMapAt > $1.leftMapAt }
                return $0.id.uuidString < $1.id.uuidString
            }
    }

    /// Deletes a closed row from the map's closed section: it moves to the history. Returns false
    /// when the row is gone, still has open tabs, or is already in the history.
    @discardableResult
    public mutating func moveToHistory(trail id: TrailID, now: Date) -> Bool {
        guard let t = trails.firstIndex(where: { $0.id == id }),
              !trails[t].hasOpenTabs, !trails[t].isInHistory else { return false }
        trails[t].historyAt = max(now, trails[t].closedAt ?? now)
        return true
    }

    /// Puts a row from the history back in the map's closed section, at the top of it. Rows with a
    /// single page always live in the history, so this does nothing for them. Returns true if the row moved.
    @discardableResult
    public mutating func restoreFromHistory(trail id: TrailID, now: Date) -> Bool {
        guard let t = trails.firstIndex(where: { $0.id == id }), trails[t].isInHistory,
              trails[t].pageTabs.count >= 2 else { return false }
        trails[t].historyAt = nil
        // Counts as a use of the row's last-used page, so the sweep does not send it straight back.
        if let last = trails[t].tabs.indices.max(by: { trails[t].tabs[$0].lastAccessedAt < trails[t].tabs[$1].lastAccessedAt }) {
            trails[t].tabs[last].lastAccessedAt = now
        }
        return true
    }

    /// Moves closed rows left unused for `historyAfter` into the history. Returns the rows moved.
    public mutating func sendStaleRowsToHistory(now: Date) -> [TrailID] {
        guard settings.historyAfter > 0 else { return [] }
        var moved: [TrailID] = []
        for t in trails.indices where !trails[t].hasOpenTabs && !trails[t].isInHistory {
            if now.timeIntervalSince(trails[t].lastTouched) >= settings.historyAfter {
                trails[t].historyAt = max(now, trails[t].closedAt ?? now)
                moved.append(trails[t].id)
            }
        }
        return moved
    }
}

/// The rows of the closed-rows history that left the map on one day, latest first.
public struct HistoryDay: Identifiable, Equatable {
    /// The start of the day.
    public let day: Date
    public var rows: [Trail]
    public var id: Date { day }

    /// "Today", "Yesterday", the weekday for the rest of the past week, then the date
    /// (with the year once it is not this one).
    public func label(now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let today = calendar.startOfDay(for: now)
        let age = calendar.dateComponents([.day], from: day, to: today).day ?? 0
        if age <= 0 { return "Today" }
        if age == 1 { return "Yesterday" }
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = locale
        let sameYear = calendar.component(.year, from: day) == calendar.component(.year, from: now)
        f.setLocalizedDateFormatFromTemplate(age < 7 ? "EEEE" : (sameYear ? "MMMd" : "yMMMd"))
        return f.string(from: day)
    }
}

extension TabMap {
    /// The closed-rows history grouped by the day each row left the map, newest first.
    public func historyDays(calendar: Calendar = .current) -> [HistoryDay] {
        var days: [HistoryDay] = []
        for row in historyRows() {
            let day = calendar.startOfDay(for: row.leftMapAt)
            if days.last?.day == day { days[days.count - 1].rows.append(row) }
            else { days.append(HistoryDay(day: day, rows: [row])) }
        }
        return days
    }
}
