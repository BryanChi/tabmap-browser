import XCTest
@testable import TabMapCore

// Goes in Tests/TabMapCoreTests.
final class SiteRulesTests: XCTestCase {
    func testSiteKeyNormalisesHost() {
        XCTAssertEqual(SiteRules.siteKey(for: URL(string: "https://WWW.Example.com:8443/a?b#c")), "example.com")
        XCTAssertEqual(SiteRules.siteKey(for: URL(string: "http://meet.google.com/abc")), "meet.google.com")
        XCTAssertEqual(SiteRules.siteKey(host: "example.com."), "example.com")
        XCTAssertEqual(SiteRules.siteKey(host: "www."), "www")  // trailing dot goes first, so nothing is stripped
    }

    func testSiteKeyIgnoresNonWebPages() {
        XCTAssertNil(SiteRules.siteKey(for: URL(string: "file:///tmp/a.html")))
        XCTAssertNil(SiteRules.siteKey(for: URL(string: "about:blank")))
        XCTAssertNil(SiteRules.siteKey(for: nil))
        XCTAssertNil(SiteRules.siteKey(host: ""))
    }

    func testCombinedDecisions() {
        XCTAssertEqual(SiteRules.combined([.allow, .allow]), .allow)
        XCTAssertEqual(SiteRules.combined([.allow, .ask]), .ask)
        XCTAssertEqual(SiteRules.combined([.allow, .block]), .block)
        XCTAssertEqual(SiteRules.combined([.ask, .block]), .block)
        XCTAssertEqual(SiteRules.combined([]), .ask)
    }

    func testZoomSteps() {
        XCTAssertEqual(SiteRules.nextZoom(from: 1.0, direction: 1), 1.1)
        XCTAssertEqual(SiteRules.nextZoom(from: 1.0, direction: -1), 0.9)
        XCTAssertEqual(SiteRules.nextZoom(from: 3.0, direction: 1), 3.0)
        XCTAssertEqual(SiteRules.nextZoom(from: 0.5, direction: -1), 0.5)
        // Off the ladder: go to the nearest step in that direction.
        XCTAssertEqual(SiteRules.nextZoom(from: 1.2, direction: 1), 1.25)
        XCTAssertEqual(SiteRules.nextZoom(from: 1.2, direction: -1), 1.15)
        XCTAssertEqual(SiteRules.clampZoom(9), 3.0)
        XCTAssertEqual(SiteRules.zoomLabel(1.25), "125%")
        XCTAssertEqual(SiteRules.zoomLabel(0.67), "67%")
    }
}
