import XCTest
@testable import TabMapCore

final class NightTimeTests: XCTestCase {
    let table = """
    # comment
    US\t+404251-0740023\tAmerica/New_York\tEastern (most areas)
    GB\t+513030-0000731\tEurope/London
    """

    func testZoneCoordinate() {
        let ny = SunTimes.coordinate(forZone: "America/New_York", table: table)!
        XCTAssertEqual(ny.latitude, 40.714, accuracy: 0.01)
        XCTAssertEqual(ny.longitude, -74.006, accuracy: 0.01)
        let london = SunTimes.coordinate(forZone: "Europe/London", table: table)!
        XCTAssertEqual(london.latitude, 51.508, accuracy: 0.01)
        XCTAssertNil(SunTimes.coordinate(forZone: "Mars/Olympus", table: table))
    }

    func testUnknownZoneFallsBackToOffset() {
        let zone = TimeZone(secondsFromGMT: -5 * 3600)!
        XCTAssertEqual(SunTimes.coordinate(for: zone, table: table).longitude, -75)
    }

    func testNewYorkSunTimes() {
        // 2026-06-21 in New York: sunrise ≈ 5:25, sunset ≈ 20:31 EDT.
        let zone = TimeZone(identifier: "America/New_York")!
        var c = DateComponents(); c.year = 2026; c.month = 6; c.day = 21; c.hour = 12
        var cal = Calendar(identifier: .gregorian); cal.timeZone = zone
        let sun = SunTimes.riseAndSet(on: cal.date(from: c)!, at: Coordinate(latitude: 40.714, longitude: -74.006), zone: zone)!
        let rise = cal.dateComponents([.hour, .minute], from: sun.rise)
        let set = cal.dateComponents([.hour, .minute], from: sun.set)
        XCTAssertEqual(rise.hour! * 60 + rise.minute!, 5 * 60 + 25, accuracy: 4)
        XCTAssertEqual(set.hour! * 60 + set.minute!, 20 * 60 + 31, accuracy: 4)
    }

    func testHoursAcrossMidnight() {
        let zone = TimeZone(identifier: "UTC")!
        let schedule = NightSchedule.hours(from: 21 * 60, to: 7 * 60)
        let place = Coordinate(latitude: 0, longitude: 0)
        let base = Date(timeIntervalSince1970: 0) // midnight UTC
        XCTAssertTrue(schedule.isOn(at: base, place: place, zone: zone))
        XCTAssertFalse(schedule.isOn(at: base.addingTimeInterval(12 * 3600), place: place, zone: zone))
        XCTAssertTrue(schedule.isOn(at: base.addingTimeInterval(22 * 3600), place: place, zone: zone))
        XCTAssertEqual(schedule.nextChange(after: base, place: place, zone: zone), base.addingTimeInterval(7 * 3600))
    }

    func testSunsetScheduleFlipsAtSunset() {
        let zone = TimeZone(identifier: "Europe/London")!
        let place = Coordinate(latitude: 51.5, longitude: -0.12)
        var cal = Calendar(identifier: .gregorian); cal.timeZone = zone
        let noon = cal.date(from: DateComponents(year: 2026, month: 11, day: 17, hour: 12))!
        XCTAssertFalse(NightSchedule.sunsetToSunrise.isOn(at: noon, place: place, zone: zone))
        let change = NightSchedule.sunsetToSunrise.nextChange(after: noon, place: place, zone: zone)!
        let hour = cal.component(.hour, from: change)
        XCTAssertEqual(hour, 16) // London sunsets around 16:05 in mid November
        XCTAssertTrue(NightSchedule.sunsetToSunrise.isOn(at: change.addingTimeInterval(60), place: place, zone: zone))
    }

    func testSiteChoice() {
        let choices = ["example.com": false, "docs.other.org": true]
        XCTAssertFalse(SiteChoice.value(for: "www.example.com", in: choices, default: true))
        XCTAssertFalse(SiteChoice.value(for: "news.example.com", in: choices, default: true))
        XCTAssertTrue(SiteChoice.value(for: "docs.other.org", in: choices, default: false))
        XCTAssertFalse(SiteChoice.value(for: "other.org", in: choices, default: false))
        XCTAssertTrue(SiteChoice.value(for: "unrelated.net", in: choices, default: true))
        XCTAssertEqual(SiteChoice.key(for: "WWW.Example.com"), "example.com")
    }
}
