import XCTest
@testable import TabMapCore

final class RowOrderTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func row(_ map: TabMap, _ tab: TabID) -> TrailID {
        map.trails.first { $0.tabs.contains { $0.id == tab } }!.id
    }

    /// Rows top to bottom, by their first tab.
    private func order(_ map: TabMap, _ o: RowOrder? = nil) -> [TabID?] {
        map.layout(order: o).open.map { $0.tabs.first?.id }
    }

    func testCreatedOrderIgnoresUse() {
        var map = TabMap()
        let first = map.openRoot(url: URL(string: "https://a.example"), now: t0)
        _ = map.openRoot(url: URL(string: "https://b.example"), now: t0.addingTimeInterval(60))
        // Using the older row puts it on top by last use...
        map.activate(first, now: t0.addingTimeInterval(600))
        map.touch(first, now: t0.addingTimeInterval(600))
        XCTAssertEqual(map.layout().open.first?.tabs.first?.id, first)
        // ...but not by creation time.
        map.settings.rowOrder = .created
        XCTAssertNotEqual(map.layout().open.first?.tabs.first?.id, first)
        XCTAssertEqual(map.layout().open.last?.tabs.first?.id, first)
        // A one-off override leaves the setting alone.
        XCTAssertEqual(map.layout(order: .lastUsed).open.first?.tabs.first?.id, first)
    }

    func testManualMoveRowPlacesBetweenAndSurvivesUse() {
        var map = TabMap()
        let a = map.openRoot(url: URL(string: "https://a.example"), now: t0)
        let b = map.openRoot(url: URL(string: "https://b.example"), now: t0.addingTimeInterval(10))
        let c = map.openRoot(url: URL(string: "https://c.example"), now: t0.addingTimeInterval(20))
        map.settings.rowOrder = .manual
        // Unranked rows keep creation order, newest on top.
        XCTAssertEqual(order(map), [c, b, a])
        let ta = row(map, a), tb = row(map, b), tc = row(map, c)
        // Move a between c and b.
        map.moveRow(ta, above: tc, below: tb)
        XCTAssertEqual(order(map), [c, a, b])
        // Move b to the top.
        map.moveRow(tb, above: nil, below: tc)
        XCTAssertEqual(order(map), [b, c, a])
        // Using a row does not move it.
        map.activate(a, now: t0.addingTimeInterval(900))
        map.touch(a, now: t0.addingTimeInterval(900))
        XCTAssertEqual(order(map), [b, c, a])
        // A new row starts on top.
        let d = map.openRoot(url: URL(string: "https://d.example"), now: t0.addingTimeInterval(1000))
        XCTAssertEqual(order(map).first, d)
    }

    func testSeedingManualKeepsCurrentOrder() {
        var map = TabMap()
        let a = map.openRoot(url: URL(string: "https://a.example"), now: t0)
        let b = map.openRoot(url: URL(string: "https://b.example"), now: t0.addingTimeInterval(10))
        map.touch(a, now: t0.addingTimeInterval(100))
        XCTAssertEqual(order(map), [a, b])
        map.seedManualRanks(from: .lastUsed)
        map.settings.rowOrder = .manual
        XCTAssertEqual(order(map), [a, b])
        let c = map.openRoot(url: URL(string: "https://c.example"), now: t0.addingTimeInterval(200))
        XCTAssertEqual(order(map), [c, a, b])
    }

    func testTimeSpentOrder() {
        var map = TabMap()
        let a = map.openRoot(url: URL(string: "https://a.example"), now: t0)
        let a2 = map.openChild(of: a, url: URL(string: "https://a2.example"), now: t0, activate: false)!
        let b = map.openRoot(url: URL(string: "https://b.example"), now: t0.addingTimeInterval(10))
        map.addTimeSpent(50, to: b)
        map.addTimeSpent(30, to: a)
        map.addTimeSpent(30, to: a2)
        XCTAssertEqual(order(map, .timeSpent), [a, b])
        map.addTimeSpent(20, to: b)
        XCTAssertEqual(map.tab(b)?.timeSpent, 70)
        XCTAssertEqual(order(map, .timeSpent), [b, a])
    }

    func testMostTabsOrder() {
        var map = TabMap()
        let a = map.openRoot(url: URL(string: "https://a.example"), now: t0)
        _ = map.openChild(of: a, url: URL(string: "https://a2.example"), now: t0, activate: false)
        let b = map.openRoot(url: URL(string: "https://b.example"), now: t0.addingTimeInterval(10))
        XCTAssertEqual(order(map, .mostTabs), [a, b])
        // Ties go by last use.
        let c = map.openRoot(url: URL(string: "https://c.example"), now: t0.addingTimeInterval(20))
        _ = map.openChild(of: c, url: URL(string: "https://c2.example"), now: t0.addingTimeInterval(20), activate: false)
        XCTAssertEqual(order(map, .mostTabs), [c, a, b])
    }

    func testOldSettingsDecodeToLastUsed() throws {
        let data = Data(#"{"maxLoadedTabs": 8}"#.utf8)
        let settings = try JSONDecoder().decode(MapSettings.self, from: data)
        XCTAssertEqual(settings.rowOrder, .lastUsed)
        XCTAssertEqual(settings.maxLoadedTabs, 8)
    }

    func testOldRowsDecodeWithoutNewFields() throws {
        var map = TabMap()
        let a = map.openRoot(url: URL(string: "https://a.example"), now: t0)
        let data = try JSONEncoder().encode(map)
        var json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        var trails = json["trails"] as! [[String: Any]]
        XCTAssertNil(trails[0]["manualRank"])
        trails[0].removeValue(forKey: "manualRank")
        json["trails"] = trails
        let back = try JSONDecoder().decode(TabMap.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(back.trails[0].manualRank)
        XCTAssertNil(back.tab(a)?.timeSpent)
    }

    func testSettingRoundTrips() throws {
        var settings = MapSettings()
        settings.rowOrder = .created
        let back = try JSONDecoder().decode(MapSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(back.rowOrder, .created)
    }
}
