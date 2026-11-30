import XCTest
@testable import TabMapCore

/// Bringing back one tab of a fully closed row brings the whole row back.
final class ReopenClosedRowTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private func url(_ s: String) -> URL { URL(string: "https://\(s).example.com/")! }

    /// An older row x (current at the end), and a row a → b → c, named by hand and marked,
    /// whose tabs were all closed a few days ago.
    private func makeClosedRow() -> (TabMap, TrailID, [TabID], TabID) {
        var map = TabMap()
        let old = now.addingTimeInterval(-5 * 24 * 3600)
        let a = map.openRoot(url: url("a"), title: "A", now: old)
        let b = map.openChild(of: a, url: url("b"), title: "B", now: old, activate: false)!
        let c = map.openChild(of: b, url: url("c"), title: "C", now: old, activate: true)!
        let row = map.trails[map.locate(a)!.trail].id
        map.rename(trail: row, to: "Trip planning")
        map.setMark(trail: row, "🏝")
        let x = map.openRoot(url: url("x"), title: "X", now: old.addingTimeInterval(10))
        for (i, id) in [a, b, c].enumerated() { map.close(id, now: old.addingTimeInterval(20 + Double(i))) }
        map.touch(x, now: now.addingTimeInterval(-60))
        return (map, row, [a, b, c], x)
    }

    private func assertWholeRowBack(_ map: TabMap, _ row: TrailID, _ ids: [TabID], active: TabID,
                                    file: StaticString = #filePath, line: UInt = #line) {
        guard let trail = map.trail(row) else { return XCTFail("row is gone", file: file, line: line) }
        XCTAssertEqual(trail.tabs.map(\.id), ids, "same tabs in the same order", file: file, line: line)
        XCTAssertTrue(trail.tabs.allSatisfy { !$0.isClosed }, "every tab is back", file: file, line: line)
        XCTAssertEqual(trail.name, "Trip planning", file: file, line: line)
        XCTAssertEqual(trail.namedByHand, true, file: file, line: line)
        XCTAssertEqual(trail.mark, "🏝", file: file, line: line)
        XCTAssertFalse(trail.needsLabel, "a hand-given name is not replaced", file: file, line: line)
        XCTAssertEqual(map.activeTabID, active, "only the clicked tab is current", file: file, line: line)
        XCTAssertEqual(map.layout().open.first?.id, row, "row is at the top, as if just used", file: file, line: line)
        XCTAssertTrue(map.layout().archived.isEmpty, file: file, line: line)
    }

    func testOpeningOneTabOfClosedRowBringsBackWholeRow() {
        var (map, row, ids, _) = makeClosedRow()
        XCTAssertEqual(map.layout().archived.map(\.id), [row], "closed row is in the closed section")

        let result = map.activate(ids[1], now: now)
        XCTAssertTrue(result.reopened)
        assertWholeRowBack(map, row, ids, active: ids[1])

        // The other tabs are not closed again by the next sweep.
        let sweep = map.sweep(now: now.addingTimeInterval(60))
        XCTAssertTrue(sweep.closed.isEmpty)
        XCTAssertTrue(map.trail(row)!.tabs.allSatisfy { !$0.isClosed })
        XCTAssertFalse(map.clearStaleLabels())
    }

    func testRowFromClosedRowsHistoryComesBackWhole() {
        var (map, row, ids, _) = makeClosedRow()
        _ = map.sendStaleRowsToHistory(now: now)
        XCTAssertTrue(map.trail(row)!.isInHistory)
        XCTAssertEqual(map.historyRows().map(\.id), [row])

        map.activate(ids[2], now: now)
        assertWholeRowBack(map, row, ids, active: ids[2])
        XCTAssertFalse(map.trail(row)!.isInHistory)
        XCTAssertTrue(map.historyRows().isEmpty)
    }

    func testReopenLastClosedBringsBackWholeClosedRow() {
        var (map, row, ids, x) = makeClosedRow()
        map.remove(x)
        XCTAssertEqual(map.reopenLastClosed(now: now), ids[2])
        assertWholeRowBack(map, row, ids, active: ids[2])
    }

    func testTabClosedAloneInLiveRowComesBackAlone() {
        var map = TabMap()
        let a = map.openRoot(url: url("a"), now: now)
        let b = map.openChild(of: a, url: url("b"), now: now, activate: false)!
        let c = map.openChild(of: b, url: url("c"), now: now, activate: true)!
        map.close(a, now: now.addingTimeInterval(1))
        map.close(b, now: now.addingTimeInterval(2))

        map.activate(b, now: now.addingTimeInterval(3))
        XCTAssertEqual(map.tab(b)?.isClosed, false)
        XCTAssertEqual(map.tab(a)?.isClosed, true, "the other closed tab stays closed")
        XCTAssertEqual(map.tab(c)?.isClosed, false)
        XCTAssertEqual(map.activeTabID, b)
    }

    func testClosedRowSurvivesRelaunchAndComesBackWhole() throws {
        let (saved, row, ids, _) = makeClosedRow()
        let data = try JSONEncoder().encode(saved)
        var map = try JSONDecoder().decode(TabMap.self, from: data)
        XCTAssertEqual(map, saved)
        XCTAssertEqual(map.layout().archived.map(\.id), [row])
        XCTAssertEqual(map.trail(row)?.name, "Trip planning")
        XCTAssertEqual(map.trail(row)?.mark, "🏝")

        map.activate(ids[0], now: now)
        assertWholeRowBack(map, row, ids, active: ids[0])
    }
}
