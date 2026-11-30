import XCTest
@testable import TabMapCore

final class ClosedHistoryTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    func u(_ s: String) -> URL { URL(string: "https://\(s).example")! }
    func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }
    let day: TimeInterval = 86400

    /// Row a (two pages) and row b (one page), both closed, plus an open row c in front.
    private func makeMap() -> (TabMap, a: TrailID, b: TrailID, c: TabID) {
        var map = TabMap()
        let a1 = map.openRoot(url: u("a1"), now: t0)
        let a2 = map.openChild(of: a1, url: u("a2"), now: at(1), activate: false)!
        let b1 = map.openRoot(url: u("b1"), now: at(2))
        let c = map.openRoot(url: u("c"), now: at(3))
        map.close(a1, now: at(10))
        map.close(a2, now: at(11))
        map.close(b1, now: at(12))
        let a = map.trails.first { $0.tabs.contains { $0.id == a1 } }!.id
        let b = map.trails.first { $0.tabs.contains { $0.id == b1 } }!.id
        return (map, a, b, c)
    }

    func testSingleTabClosedRowsLiveInHistoryNotTheMap() {
        let (map, a, b, _) = makeMap()
        XCTAssertEqual(map.layout().archived.map(\.id), [a])
        XCTAssertEqual(map.historyRows().map(\.id), [b])
    }

    func testOpenSingleTabRowsStayInTheMap() {
        let (map, _, _, c) = makeMap()
        XCTAssertEqual(map.layout().open.flatMap { $0.tabs.map(\.id) }, [c])
    }

    func testDeletingAClosedRowMovesItToHistory() {
        var (map, a, b, _) = makeMap()
        XCTAssertTrue(map.moveToHistory(trail: a, now: at(20)))
        XCTAssertTrue(map.layout().archived.isEmpty)
        XCTAssertEqual(map.historyRows().map(\.id), [a, b], "most recently removed first")
        XCTAssertFalse(map.moveToHistory(trail: a, now: at(21)), "already there")
    }

    func testOpenRowsCannotBeMovedToHistory() {
        var (map, _, _, c) = makeMap()
        let trail = map.trails.first { $0.tabs.contains { $0.id == c } }!.id
        XCTAssertFalse(map.moveToHistory(trail: trail, now: at(20)))
    }

    func testReopeningATabBringsItsRowBackToTheMap() {
        var (map, a, _, _) = makeMap()
        map.moveToHistory(trail: a, now: at(20))
        let tab = map.trail(a)!.tabs[0].id
        map.activate(tab, now: at(30))
        XCTAssertTrue(map.layout().open.contains { $0.id == a })
        XCTAssertFalse(map.historyRows().contains { $0.id == a })
        // Closing it again puts it back in the closed section, not straight into the history.
        for id in map.trail(a)!.openTabs.map(\.id) { map.close(id, now: at(40)) }
        XCTAssertEqual(map.layout().archived.map(\.id), [a])
    }

    func testUnusedClosedRowsMoveToHistoryAfterTheSetTime() {
        var (map, a, _, _) = makeMap()
        map.settings.historyAfter = 3 * day
        XCTAssertTrue(map.sendStaleRowsToHistory(now: at(2 * day)).isEmpty)
        XCTAssertEqual(map.sendStaleRowsToHistory(now: at(3 * day + 20)), [a])
        XCTAssertTrue(map.layout().archived.isEmpty)
    }

    func testSweepReportsRowsMovedToHistory() {
        var (map, a, _, c) = makeMap()
        map.settings.historyAfter = 1 * day
        map.settings.closeAfter = 100 * day
        map.touch(c, now: at(2 * day))
        let result = map.sweep(now: at(2 * day))
        XCTAssertEqual(result.toHistory, [a])
        XCTAssertFalse(result.isEmpty)
    }

    func testZeroMeansNeverMoveAutomatically() {
        var (map, _, _, _) = makeMap()
        map.settings.historyAfter = 0
        XCTAssertTrue(map.sendStaleRowsToHistory(now: at(365 * day)).isEmpty)
    }

    func testRestoringPutsARowBackInTheClosedSection() {
        var (map, a, b, _) = makeMap()
        map.settings.historyAfter = 1 * day
        map.moveToHistory(trail: a, now: at(20))
        XCTAssertTrue(map.restoreFromHistory(trail: a, now: at(5 * day)))
        XCTAssertEqual(map.layout().archived.map(\.id), [a])
        XCTAssertTrue(map.sendStaleRowsToHistory(now: at(5 * day + 60)).isEmpty, "a restore counts as a use")
        XCTAssertFalse(map.restoreFromHistory(trail: b, now: at(5 * day)), "single-tab rows stay in the history")
    }

    func testHistorySearchMatchesAnyTabAndKeepsWholeRows() {
        var (map, a, _, _) = makeMap()
        map.moveToHistory(trail: a, now: at(20))
        XCTAssertEqual(map.historyRows(matching: "a2").map(\.id), [a])
        XCTAssertEqual(map.historyRows(matching: "a2").first?.tabs.count, 2)
        XCTAssertTrue(map.historyRows(matching: "zzz").isEmpty)
    }

    func testOldSettingsDecodeWithTheDefault() throws {
        let json = #"{"sleepAfter": 60}"#.data(using: .utf8)!
        let settings = try JSONDecoder().decode(MapSettings.self, from: json)
        XCTAssertEqual(settings.historyAfter, 3 * day)
    }

    // MARK: Days

    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    func testHistoryIsGroupedByTheDayRowsLeftTheMap() {
        var (map, a, b, _) = makeMap()
        map.moveToHistory(trail: a, now: at(2 * day))
        let one = map.openRoot(url: u("d"), now: at(2 * day))
        map.close(one, now: at(2 * day + 60))
        let d = map.trails.first { $0.tabs.contains { $0.id == one } }!.id
        let days = map.historyDays(calendar: utc)
        XCTAssertEqual(days.map { $0.rows.map(\.id) }, [[d, a], [b]], "newest day first, newest row first")
        XCTAssertEqual(days.map(\.day), days.map { utc.startOfDay(for: $0.day) })
        XCTAssertEqual(days.flatMap(\.rows).map(\.id), map.historyRows().map(\.id))
    }

    func testNoHistoryNoDays() {
        XCTAssertTrue(TabMap().historyDays(calendar: utc).isEmpty)
    }

    func testDayLabels() {
        let en = Locale(identifier: "en_US")
        let today = utc.startOfDay(for: t0) // 15 January 2027, a Friday
        func label(_ daysAgo: Int) -> String {
            HistoryDay(day: utc.date(byAdding: .day, value: -daysAgo, to: today)!, rows: [])
                .label(now: t0, calendar: utc, locale: en)
        }
        XCTAssertEqual(label(0), "Today")
        XCTAssertEqual(label(1), "Yesterday")
        XCTAssertEqual(label(2), "Wednesday")
        XCTAssertEqual(label(6), "Saturday")
        XCTAssertEqual(label(7), "Jan 8")
        XCTAssertEqual(label(20), "Dec 26, 2026")
    }

    func testReopeningJustOneTabLeavesTheRestOfItsRowClosed() {
        var (map, a, _, c) = makeMap()
        map.moveToHistory(trail: a, now: at(20))
        let tabs = map.trail(a)!.tabs.map(\.id)
        XCTAssertTrue(map.reopen([tabs[1]], now: at(30)))
        XCTAssertFalse(map.trail(a)!.isInHistory)
        XCTAssertEqual(map.trail(a)!.openTabs.map(\.id), [tabs[1]])
        XCTAssertTrue(map.tab(tabs[0])!.isClosed)
        XCTAssertEqual(map.activeTabID, c, "nothing is opened")
        // Opening it now does not bring the others back either.
        map.activate(tabs[1], now: at(31))
        XCTAssertTrue(map.tab(tabs[0])!.isClosed)
    }
}
