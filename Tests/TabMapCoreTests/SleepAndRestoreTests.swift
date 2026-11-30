import XCTest
@testable import TabMapCore

final class SleepAndRestoreTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private func url(_ s: String) -> URL { URL(string: "https://\(s).example.com/")! }

    /// Rows opened a minute apart; the last one opened is current.
    private func makeMap(rows: Int = 8, maxLoaded: Int = 12) -> (TabMap, [TabID]) {
        var map = TabMap()
        map.settings.maxLoadedTabs = maxLoaded
        var ids: [TabID] = []
        for i in 0..<rows {
            ids.append(map.openRoot(url: url("r\(i)"), now: now.addingTimeInterval(Double(i - rows) * 60)))
        }
        return (map, ids)
    }

    func testNormalPressureMatchesPlainRule() {
        let (map, ids) = makeMap()
        XCTAssertEqual(map.tabsToSleep(loaded: ids, now: now, pressure: .normal),
                       map.tabsToSleep(loaded: ids, now: now))
        XCTAssertTrue(map.tabsToSleep(loaded: ids, now: now, pressure: .normal).isEmpty)
    }

    func testWarningKeepsOnlyMostRecentBackgroundPages() {
        let (map, ids) = makeMap(maxLoaded: 12) // keeps 12 / 4 = 3
        let asleep = Set(map.tabsToSleep(loaded: ids, now: now, pressure: .warning))
        let active = ids.last!
        XCTAssertFalse(asleep.contains(active))
        // The three most recent background tabs stay; the four older ones go.
        XCTAssertEqual(asleep, Set(ids[0..<4]))
    }

    func testCriticalSleepsEveryBackgroundPage() {
        let (map, ids) = makeMap()
        let asleep = map.tabsToSleep(loaded: ids, now: now, pressure: .critical)
        XCTAssertEqual(Set(asleep), Set(ids.dropLast()))
        XCTAssertEqual(asleep.count, Set(asleep).count, "no tab listed twice")
    }

    func testPressureNeverSleepsTheOtherHalfOfASplit() {
        let made = makeMap(rows: 1)
        var map = made.0
        let ids = made.1
        let right = map.openChild(of: ids[0], url: url("b"), now: now, activate: false)!
        _ = map.split(ids[0], with: right)
        let asleep = map.tabsToSleep(loaded: [ids[0], right], now: now, pressure: .critical)
        XCTAssertTrue(asleep.isEmpty)
    }

    func testPagesKeptUnderPressureHasAFloor() {
        XCTAssertEqual(TabMap.pagesKeptUnderPressure(2), 1)
        XCTAssertEqual(TabMap.pagesKeptUnderPressure(12), 3)
        XCTAssertEqual(TabMap.pagesKeptUnderPressure(60), 15)
    }

    func testBackgroundTabsLeavesActive() {
        let (map, ids) = makeMap(rows: 3)
        XCTAssertEqual(map.backgroundTabs(loaded: ids), Array(ids.dropLast()))
    }

    func testBusyPagesStayAwake() {
        XCTAssertTrue(PageActivity().maySleep)
        XCTAssertFalse(PageActivity(playingMedia: true).maySleep)
        XCTAssertFalse(PageActivity(capturing: true).maySleep)
        XCTAssertFalse(PageActivity(unsentInput: true).maySleep)
    }

    // MARK: Downtime

    func testDowntimeDoesNotCountTowardsClosing() {
        let made = makeMap(rows: 3) // ids[1] is an open background tab, ids[2] is current
        var map = made.0
        let ids = made.1
        let closedID = ids[0]
        _ = map.close(closedID, now: now)
        let lastAlive = now
        let later = now.addingTimeInterval(3 * 86400) // three days with Tabmap not running
        let before = map.tab(ids[1])!.lastAccessedAt
        XCTAssertTrue(map.skipDowntime(lastAlive: lastAlive, now: later))
        XCTAssertEqual(map.tab(ids[1])!.lastAccessedAt, before.addingTimeInterval(3 * 86400))
        XCTAssertTrue(map.sweep(now: later).closed.isEmpty, "nothing closes on launch after a long break")
        XCTAssertEqual(map.tab(closedID)!.closedAt, now, "closed tabs keep their close time")
    }

    func testShortGapIsIgnored() {
        let made = makeMap(rows: 1)
        var map = made.0
        let ids = made.1
        let before = map.tab(ids[0])!.lastAccessedAt
        XCTAssertFalse(map.skipDowntime(lastAlive: now, now: now.addingTimeInterval(60)))
        XCTAssertEqual(map.tab(ids[0])!.lastAccessedAt, before)
    }

    // MARK: Backups

    func testBackupIsDueAfterInterval() {
        XCTAssertTrue(StateBackups.isDue(last: nil, now: now))
        XCTAssertFalse(StateBackups.isDue(last: now.addingTimeInterval(-60), now: now))
        XCTAssertTrue(StateBackups.isDue(last: now.addingTimeInterval(-StateBackups.interval), now: now))
    }

    func testBackupPruningKeepsRecentAndOnePerDay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let day: TimeInterval = 86400
        // Noon UTC on some day, so +/- a few hours stays within the day.
        let base = Date(timeIntervalSince1970: 1_700_000_000 - 1_700_000_000.truncatingRemainder(dividingBy: day) + day / 2)
        let recent = (0..<6).map { base.addingTimeInterval(Double(-$0) * 600) }
        let olderToday = base.addingTimeInterval(-3 * 3600)              // same day as the recent ones
        let yesterdayLate = base.addingTimeInterval(-day + 3600)
        let yesterdayEarly = base.addingTimeInterval(-day - 3600)
        let twoWeeksAgo = base.addingTimeInterval(-14 * day)
        let all = recent + [olderToday, yesterdayLate, yesterdayEarly, twoWeeksAgo]
        let deleted = Set(StateBackups.toDelete(all, now: base, calendar: calendar))
        XCTAssertEqual(deleted, [olderToday, yesterdayEarly, twoWeeksAgo])
    }

    func testBackupFileNamesRoundTrip() {
        let date = Date(timeIntervalSince1970: 1_234_567)
        let name = StateBackups.fileName(for: date)
        XCTAssertEqual(StateBackups.date(fromFileName: name), date)
        XCTAssertNil(StateBackups.date(fromFileName: "state.json"))
        XCTAssertNil(StateBackups.date(fromFileName: "state-unreadable-12.json"))
    }
}
