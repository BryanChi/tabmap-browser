import XCTest
@testable import TabMapCore

final class AddressSuggestionsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func tab(_ address: String, _ title: String) -> MapTab {
        MapTab(url: URL(string: address)!, title: title, now: now)
    }

    private func visits(_ pages: [(String, String, Int)]) -> VisitIndex {
        var index = VisitIndex()
        for (address, title, count) in pages {
            for _ in 0..<count { index.record(URL(string: address)!, title: title, now: now) }
        }
        return index
    }

    private func suggest(_ query: String, tabs: [MapTab] = [], active: TabID? = nil,
                         bookmarks: [Bookmark] = [], visits: VisitIndex = VisitIndex()) -> [AddressSuggestion] {
        AddressSuggester.suggestions(for: query, tabs: tabs, activeTab: active, bookmarks: bookmarks,
                                     visits: visits, now: now)
    }

    func testMatchesInTheMiddleOfTitleAndAddress() {
        let index = visits([("https://github.com/apple/swift", "Swift Programming Language", 1),
                            ("https://news.ycombinator.com", "Hacker News", 1)])
        XCTAssertEqual(suggest("hub", visits: index).map(\.url.host), ["github.com"])
        XCTAssertEqual(suggest("programming", visits: index).map(\.url.host), ["github.com"])
        XCTAssertEqual(suggest("combinator", visits: index).map(\.url.host), ["news.ycombinator.com"])
        XCTAssertEqual(suggest("NEWS", visits: index).map(\.url.host), ["news.ycombinator.com"])
    }

    func testEveryWordHasToMatchSomewhere() {
        let index = visits([("https://github.com/apple/swift", "Swift", 1),
                            ("https://github.com/rust-lang/rust", "Rust", 1)])
        XCTAssertEqual(suggest("github swift", visits: index).map(\.title), ["Swift"])
        XCTAssertTrue(suggest("github kotlin", visits: index).isEmpty)
    }

    func testAllThreeSourcesAndOpenTabWinsForTheSamePage() {
        let open = tab("https://www.example.com/ramen/", "Ramen place")
        let mark = Bookmark(url: URL(string: "https://example.com/udon")!, title: "Udon place", now: now)
        let index = visits([("https://example.com/ramen", "Ramen place", 5),
                            ("https://example.com/soba", "Soba place", 1)])
        let found = suggest("place", tabs: [open], bookmarks: [mark], visits: index)
        XCTAssertEqual(found.count, 3)
        XCTAssertEqual(found.first?.source, .openTab(open.id))
        XCTAssertTrue(found.contains { $0.source == .bookmark && $0.title == "Udon place" })
        XCTAssertTrue(found.contains { $0.source == .history && $0.title == "Soba place" })
    }

    func testCurrentClosedAndBlankTabsAreLeftOut() {
        let current = tab("https://example.com/a", "Alpha")
        var closed = tab("https://example.com/b", "Alpha two")
        closed.closedAt = now
        let blank = MapTab(url: nil, now: now)
        XCTAssertTrue(suggest("alpha", tabs: [current, closed, blank], active: current.id).isEmpty)
    }

    func testStartOfSiteRanksAboveTheMiddle() {
        let index = visits([("https://mailchimp.com", "Mailchimp", 1),
                            ("https://gmail.com", "Inbox", 1)])
        XCTAssertEqual(suggest("mail", visits: index).first?.url.host, "mailchimp.com")
    }

    func testTypedSchemeAndWWWAreIgnoredAndLimitHolds() {
        let pages = (0..<20).map { ("https://site\($0).com", "Site \($0)", 1) }
        let index = visits(pages)
        XCTAssertEqual(suggest("https://www.site1", visits: index).first?.url.host, "site1.com")
        XCTAssertEqual(suggest("site", visits: index).count, AddressSuggester.defaultLimit)
        XCTAssertTrue(suggest("   ", visits: index).isEmpty)
    }
}
