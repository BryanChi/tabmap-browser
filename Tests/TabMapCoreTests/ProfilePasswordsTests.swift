import XCTest
@testable import TabMapCore

final class ProfilePasswordsTests: XCTestCase {
    private let personal = Profile(name: "Personal", color: 0, isDefault: true)
    private let work = Profile(id: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!, name: "Work", color: 1)
    private let other = Profile(name: "Other", color: 2)

    func testDefaultProfileIsUntagged() {
        XCTAssertNil(ProfilePasswords.tag(for: personal))
    }

    func testOtherProfileTag() {
        XCTAssertEqual(ProfilePasswords.tag(for: work), "tabmap-profile-11111111-2222-3333-4444-555555555555")
    }

    func testDefaultSeesUntaggedAndForeignDomains() {
        XCTAssertTrue(ProfilePasswords.belongs(securityDomain: nil, to: personal))
        XCTAssertTrue(ProfilePasswords.belongs(securityDomain: "", to: personal))
        XCTAssertTrue(ProfilePasswords.belongs(securityDomain: "example.com", to: personal))
    }

    func testDefaultDoesNotSeeProfileItems() {
        XCTAssertFalse(ProfilePasswords.belongs(securityDomain: ProfilePasswords.tag(for: work), to: personal))
        XCTAssertFalse(ProfilePasswords.belongs(securityDomain: "TABMAP-PROFILE-abc", to: personal))
    }

    func testProfileSeesOnlyItsOwn() {
        XCTAssertTrue(ProfilePasswords.belongs(securityDomain: ProfilePasswords.tag(for: work), to: work))
        XCTAssertFalse(ProfilePasswords.belongs(securityDomain: nil, to: work))
        XCTAssertFalse(ProfilePasswords.belongs(securityDomain: "", to: work))
        XCTAssertFalse(ProfilePasswords.belongs(securityDomain: ProfilePasswords.tag(for: other), to: work))
    }
}
