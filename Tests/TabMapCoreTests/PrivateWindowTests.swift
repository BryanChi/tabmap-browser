import XCTest
@testable import TabMapCore

final class PrivateWindowTests: XCTestCase {
    func testPrivateFlagIsRecognised() {
        XCTAssertTrue(ProfileLaunch.isPrivate(["Tabmap", "--private"]))
        XCTAssertFalse(ProfileLaunch.isPrivate(["Tabmap", "--profile", UUID().uuidString]))
    }

    func testArgumentsRoundTripAWebAddress() {
        let url = URL(string: "https://example.com/a?b=1")!
        let args = ProfileLaunch.privateArguments(opening: url)
        XCTAssertTrue(ProfileLaunch.isPrivate(args))
        XCTAssertEqual(ProfileLaunch.requestedURL(in: args), url)
    }

    func testOnlyWebAddressesAreOpened() {
        XCTAssertEqual(ProfileLaunch.privateArguments(opening: URL(string: "file:///etc/passwd")!), ["--private"])
        XCTAssertNil(ProfileLaunch.requestedURL(in: ["--private", "--open=javascript:alert(1)"]))
        XCTAssertNil(ProfileLaunch.requestedURL(in: ["--private", "--open="]))
    }

    func testAddressStaysInOneDashArgument() {
        // A bare address argument would be taken by AppKit as a document to open at launch.
        let args = ProfileLaunch.privateArguments(opening: URL(string: "https://example.com")!)
        XCTAssertTrue(args.allSatisfy { $0.hasPrefix("-") })
    }

    func testPrivateProfileIsNotInTheBook() {
        let book = ProfileBook()
        let profile = ProfileLaunch.privateProfile()
        XCTAssertNil(book.profile(profile.id))
        XCTAssertFalse(profile.isDefault)
    }
}
