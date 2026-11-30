import XCTest
@testable import TabMapCore

final class EmojiCatalogTests: XCTestCase {
    func testCatalogIsLargeAndHasNoRepeats() {
        let all = EmojiCatalog.all
        XCTAssertGreaterThan(all.count, 1200)
        XCTAssertEqual(Set(all.map(\.character)).count, all.count)
    }

    func testEveryCategoryButRecentHasEmoji() {
        for category in EmojiCategory.allCases where category != .recent {
            XCTAssertGreaterThan(EmojiCatalog.emoji(in: category).count, 30, category.title)
        }
        XCTAssertTrue(EmojiCatalog.emoji(in: .recent).isEmpty)
    }

    func testCommonEmojiLandInTheirCategories() {
        func category(_ c: String) -> EmojiCategory? { EmojiCatalog.all.first { $0.character == c }?.category }
        XCTAssertEqual(category("😀"), .smileys)
        XCTAssertEqual(category("👍"), .smileys)
        XCTAssertEqual(category("🐶"), .nature)
        XCTAssertEqual(category("🔥"), .nature)
        XCTAssertEqual(category("🍕"), .food)
        XCTAssertEqual(category("⚽"), .activity)
        XCTAssertEqual(category("🚀"), .travel)
        XCTAssertEqual(category("💡"), .objects)
        XCTAssertEqual(category("❤️"), .symbols)
        XCTAssertEqual(category("🏁"), .flags)
        XCTAssertEqual(category("🇺🇸"), .flags)
    }

    func testTextDefaultEmojiGetEmojiPresentation() {
        XCTAssertTrue(EmojiCatalog.all.contains { $0.character == "❤️" })
        XCTAssertFalse(EmojiCatalog.all.contains { $0.character == "\u{2764}" })
    }

    func testPartsOfSequencesAreLeftOut() {
        let parts: [UInt32] = [0x1F3FB, 0x1F1E6, 0x1F9B0, 0x200D, 0xFE0F]
        for part in parts {
            let s = String(Unicode.Scalar(part)!)
            XCTAssertFalse(EmojiCatalog.all.contains { $0.character == s || $0.character == s + "\u{FE0F}" })
        }
    }

    func testCountryFlags() {
        let flags = EmojiCatalog.emoji(in: .flags)
        XCTAssertGreaterThan(flags.count, 200)
        XCTAssertTrue(flags.contains { $0.character == "🇯🇵" })
        XCTAssertEqual(EmojiCatalog.search("japan").first?.character, "🇯🇵")
        XCTAssertTrue(EmojiCatalog.search("flag fr").contains { $0.character == "🇫🇷" })
    }

    func testSearchByName() {
        XCTAssertEqual(EmojiCatalog.search("fire").first?.character, "🔥")
        let hearts = EmojiCatalog.search("heart")
        XCTAssertGreaterThan(hearts.count, 10)
        XCTAssertTrue(hearts.contains { $0.character == "❤️" })
        XCTAssertTrue(EmojiCatalog.search("FIRE ").contains { $0.character == "🔥" })
        XCTAssertTrue(EmojiCatalog.search("").isEmpty)
        XCTAssertTrue(EmojiCatalog.search("zzqqxx").isEmpty)
    }

    func testSearchNeedsEveryWordAndPrefersWordStarts() {
        let results = EmojiCatalog.search("cat face")
        XCTAssertFalse(results.isEmpty)
        XCTAssertTrue(results.allSatisfy { $0.keywords.contains("cat") && $0.keywords.contains("face") })
        // Names with a word starting "car" (racing car) come before ones that only contain it (scarf).
        let car = EmojiCatalog.search("car")
        let firstMidWord = car.firstIndex { !$0.keywords.split(separator: " ").contains { $0.hasPrefix("car") } }
        let lastWordStart = car.lastIndex { $0.name.split(separator: " ").contains { $0.hasPrefix("car") } }
        if let firstMidWord, let lastWordStart { XCTAssertLessThan(lastWordStart, firstMidWord) }
    }

    func testSearchAliases() {
        XCTAssertTrue(EmojiCatalog.search("lol").contains { $0.character == "😂" })
        XCTAssertTrue(EmojiCatalog.search("idea").contains { $0.character == "💡" })
    }

    func testSearchForTheEmojiItself() {
        XCTAssertEqual(EmojiCatalog.search("🔥").map(\.character), ["🔥"])
    }

    func testRecentsOrdering() {
        var list: [String] = []
        list = EmojiCatalog.recents(adding: "🔥", to: list)
        list = EmojiCatalog.recents(adding: "⭐️", to: list)
        list = EmojiCatalog.recents(adding: "🔥", to: list)
        XCTAssertEqual(list, ["🔥", "⭐️"])
        XCTAssertEqual(EmojiCatalog.recents(adding: " ", to: list), list)
        let many = (0..<20).map { String(UnicodeScalar(0x1F600 + $0)!) }
        let capped = many.reduce([String]()) { EmojiCatalog.recents(adding: $1, to: $0) }
        XCTAssertEqual(capped.count, 16)
        XCTAssertEqual(capped.first, many.last)
    }
}
