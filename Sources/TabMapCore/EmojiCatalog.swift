import Foundation

// Every emoji the system knows, sorted into the usual picker categories, for marking a row.
// Built once from Unicode properties (so it grows with the OS), plus a flag for each country code.
// Search matches Unicode names ("fire", "heart"), country names for flags, and a few everyday aliases.

public enum EmojiCategory: String, CaseIterable, Sendable {
    case recent, smileys, nature, food, activity, travel, objects, symbols, flags

    public var title: String {
        switch self {
        case .recent: return "Recent"
        case .smileys: return "Smileys & People"
        case .nature: return "Animals & Nature"
        case .food: return "Food & Drink"
        case .activity: return "Activity"
        case .travel: return "Travel & Places"
        case .objects: return "Objects"
        case .symbols: return "Symbols"
        case .flags: return "Flags"
        }
    }

    /// SF Symbol for the category's tab.
    public var symbolName: String {
        switch self {
        case .recent: return "clock"
        case .smileys: return "face.smiling"
        case .nature: return "leaf"
        case .food: return "fork.knife"
        case .activity: return "figure.run"
        case .travel: return "car"
        case .objects: return "lightbulb"
        case .symbols: return "heart"
        case .flags: return "flag"
        }
    }
}

public struct Emoji: Hashable, Sendable {
    public let character: String
    /// Lowercased Unicode name, or "flag: <country>" for flags.
    public let name: String
    public let category: EmojiCategory
    /// Everything search looks at: the name plus any aliases, lowercased.
    let keywords: String
}

public enum EmojiCatalog {
    /// The whole list in picker order, built on first use.
    public static let all: [Emoji] = build()

    private static let byCategory: [EmojiCategory: [Emoji]] = Dictionary(grouping: all, by: \.category)

    public static func emoji(in category: EmojiCategory) -> [Emoji] {
        byCategory[category] ?? []
    }

    /// The emoji whose name, country or alias matches every word of the query. Names with a word
    /// starting with the query come first, then those that merely contain it; otherwise picker order.
    public static func search(_ query: String) -> [Emoji] {
        let q = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        if let exact = all.first(where: { $0.character == q }) { return [exact] }
        let words = q.split(whereSeparator: { $0 == " " }).map(String.init)
        var ranked: [(rank: Int, index: Int, emoji: Emoji)] = []
        for (index, emoji) in all.enumerated() {
            guard words.allSatisfy({ emoji.keywords.contains($0) }) else { continue }
            let rank: Int
            if emoji.name == q || emoji.name == "flag: \(q)" {
                rank = 0
            } else if words.allSatisfy({ startsWord($0, in: emoji.name) }) {
                rank = 1
            } else if words.allSatisfy({ startsWord($0, in: emoji.keywords) }) {
                rank = 2
            } else {
                rank = 3
            }
            ranked.append((rank, index, emoji))
        }
        return ranked.sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }.map(\.emoji)
    }

    /// Recently used marks, newest first, without repeats, at most `limit`.
    public static func recents(adding mark: String, to list: [String], limit: Int = 16) -> [String] {
        let clean = mark.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return Array(list.prefix(limit)) }
        return Array(([clean] + list.filter { $0 != clean }).prefix(limit))
    }

    private static func startsWord(_ word: String, in text: String) -> Bool {
        var search = text.startIndex..<text.endIndex
        while let found = text.range(of: word, range: search) {
            if found.lowerBound == text.startIndex { return true }
            let before = text[text.index(before: found.lowerBound)]
            if !before.isLetter && !before.isNumber { return true }
            search = found.upperBound..<text.endIndex
        }
        return false
    }

    // MARK: Building

    private static func build() -> [Emoji] {
        var buckets: [EmojiCategory: [Emoji]] = [:]
        var seen = Set<String>()
        for range in scanRanges {
            for value in range {
                guard let scalar = Unicode.Scalar(value) else { continue }
                let category = category(of: scalar)
                let props = scalar.properties
                guard props.isEmoji, !props.isEmojiModifier, !excluded(value) else { continue }
                let character = props.isEmojiPresentation ? String(scalar) : String(scalar) + "\u{FE0F}"
                guard let rawName = props.name, seen.insert(character).inserted else { continue }
                let name = rawName.lowercased()
                let extra = aliases[character] ?? aliases[String(scalar)] ?? ""
                buckets[category, default: []].append(
                    Emoji(character: character, name: name, category: category, keywords: "\(name) \(extra)"))
            }
        }
        for (character, name) in sequences where seen.insert(character).inserted {
            buckets[.flags, default: []].append(Emoji(character: character, name: name, category: .flags, keywords: name))
        }
        buckets[.flags, default: []].append(contentsOf: countryFlags().filter { seen.insert($0.character).inserted })
        return EmojiCategory.allCases.flatMap { buckets[$0] ?? [] }
    }

    private static func countryFlags() -> [Emoji] {
        let english = Locale(identifier: "en_US")
        let codes: [String]
        if #available(macOS 13, iOS 16, *) {
            codes = Locale.Region.isoRegions.map(\.identifier).filter { $0.count == 2 && $0.allSatisfy(\.isLetter) }
        } else {
            codes = Locale.isoRegionCodes
        }
        var flags: [(country: String, emoji: Emoji)] = []
        for code in Set(codes.map { $0.uppercased() }) {
            guard let country = english.localizedString(forRegionCode: code), country != code else { continue }
            var flag = ""
            for letter in code.unicodeScalars {
                guard let indicator = Unicode.Scalar(0x1F1E6 + letter.value - 65) else { continue }
                flag.unicodeScalars.append(indicator)
            }
            let local = Locale.current.localizedString(forRegionCode: code) ?? country
            let keywords = "flag: \(country.lowercased()) \(local.lowercased()) \(code.lowercased())"
            flags.append((country, Emoji(character: flag, name: "flag: \(country.lowercased())", category: .flags,
                                         keywords: keywords)))
        }
        return flags.sorted { $0.country.localizedCompare($1.country) == .orderedAscending }.map(\.emoji)
    }

    /// Where emoji live: Latin-1 (©, ®), general punctuation through misc. technical, arrows,
    /// dingbats, CJK symbols, and the supplementary emoji planes.
    private static let scanRanges: [ClosedRange<UInt32>] = [
        0x00A9...0x00AE, 0x203C...0x2BFF, 0x3030...0x3299, 0x1F000...0x1FAFF,
    ]

    /// Parts of sequences rather than emoji of their own: regional indicators, hair components,
    /// joiners and keycap marks.
    private static func excluded(_ value: UInt32) -> Bool {
        (0x1F1E6...0x1F1FF).contains(value) || (0x1F9B0...0x1F9B3).contains(value)
            || value == 0x200D || value == 0x20E3 || value == 0xFE0F
    }

    /// A few flags that are sequences rather than letter pairs.
    private static let sequences: [(String, String)] = [
        ("🏁", "chequered flag"), ("🚩", "triangular flag"), ("🎌", "crossed flags"),
        ("🏴", "waving black flag"), ("🏳️", "waving white flag"),
        ("🏳️‍🌈", "rainbow flag pride"), ("🏳️‍⚧️", "transgender flag"), ("🏴‍☠️", "pirate flag"),
    ]

    /// Everyday words that are not in the Unicode names.
    private static let aliases: [String: String] = [
        "😂": "lol laugh", "🤣": "lol laugh", "😀": "happy smile", "😃": "happy", "😄": "happy laugh",
        "😊": "happy blush", "🙂": "smile", "😢": "sad", "😭": "sad sob", "😞": "sad",
        "😎": "cool sunglasses", "🤔": "think hmm", "😍": "love", "🥰": "love", "😡": "angry mad",
        "❤": "love", "❤️": "love", "💕": "love", "👍": "yes ok like approve", "👎": "no dislike",
        "✅": "done check yes", "✔️": "done check", "❌": "no cross wrong", "⭐": "favorite",
        "⭐️": "favorite", "🌟": "favorite", "💡": "idea", "💼": "work job", "🏠": "home",
        "🏡": "home", "🛒": "shop cart", "💰": "money", "💵": "money cash", "🎵": "music",
        "🎶": "music", "📌": "pin", "📍": "pin location", "🔥": "hot lit", "🎉": "party celebrate",
        "🚀": "launch ship", "🐛": "bug", "⚠️": "warning", "📝": "note todo", "✈️": "travel flight plane",
        "🧪": "test experiment", "📚": "read study", "🎮": "game", "💻": "computer code",
        "🍕": "food", "☕": "coffee", "☕️": "coffee", "🐶": "dog puppy", "🐱": "cat kitty",
    ]

    // MARK: Categories

    /// First match wins, so narrow ranges sit above the blocks they carve out of.
    private static let table: [(ClosedRange<UInt32>, EmojiCategory)] = [
        (0x1F3C1...0x1F3C1, .flags), (0x1F38C...0x1F38C, .flags),
        // Strays that the broader ranges below would put in the wrong place
        (0x1F490...0x1F490, .nature), (0x1F492...0x1F492, .travel), (0x1F90D...0x1F90E, .symbols),
        (0x1F940...0x1F940, .nature), (0x1F944...0x1F944, .food), (0x1F9AF...0x1F9AF, .objects),
        (0x1F9B4...0x1F9B4, .objects), (0x1F9BC...0x1F9BF, .objects), (0x1F9CC...0x1F9CC, .smileys),
        (0x26CF...0x26D3, .objects), (0x1F6B2...0x1F6B2, .travel), (0x1F6BD...0x1F6BD, .objects),
        (0x1F6BF...0x1F6C1, .objects), (0x1F3F5...0x1F3F5, .nature), (0x1F3F7...0x1F3F7, .objects),
        (0x1F3FA...0x1F3FA, .objects),
        // Smileys & people inside other blocks
        (0x263A...0x263A, .smileys), (0x2639...0x2639, .smileys), (0x261D...0x261D, .smileys),
        (0x270A...0x270D, .smileys), (0x26F9...0x26F9, .activity),
        (0x1F440...0x1F450, .smileys), (0x1F463...0x1F487, .smileys), (0x1F48B...0x1F48B, .smileys),
        (0x1F48F...0x1F491, .smileys), (0x1F4A9...0x1F4A9, .smileys), (0x1F4AA...0x1F4AA, .smileys),
        (0x1F574...0x1F575, .smileys), (0x1F57A...0x1F57A, .smileys), (0x1F590...0x1F596, .smileys),
        (0x1F5E3...0x1F5E3, .smileys), (0x1F600...0x1F64F, .smileys),
        (0x1F6B6...0x1F6B6, .smileys), (0x1F6C0...0x1F6C0, .objects), (0x1F6CC...0x1F6CC, .objects),
        (0x1F90C...0x1F90F, .smileys), (0x1F910...0x1F92F, .smileys), (0x1F930...0x1F939, .smileys),
        (0x1F93A...0x1F93F, .activity), (0x1F970...0x1F97A, .smileys), (0x1F9B5...0x1F9BB, .smileys),
        (0x1F9CD...0x1F9DF, .smileys), (0x1F9E0...0x1F9E0, .smileys), (0x1FAC0...0x1FAC5, .smileys),
        (0x1FAE0...0x1FAEF, .smileys), (0x1FAF0...0x1FAFF, .smileys), (0x1F9D0...0x1F9D0, .smileys),
        (0x1F3C3...0x1F3C4, .activity), (0x1F3CA...0x1F3CC, .activity),

        // Hearts and other symbols scattered among pictographs
        (0x2763...0x2767, .symbols), (0x1F493...0x1F49F, .symbols), (0x1F5A4...0x1F5A4, .symbols),
        (0x1F90D...0x1F90E, .symbols), (0x1F9E1...0x1F9E1, .symbols), (0x1FA75...0x1FA77, .symbols),
        (0x1F4A2...0x1F4A2, .symbols), (0x1F4A4...0x1F4A6, .symbols), (0x1F4A8...0x1F4A8, .nature),
        (0x1F4A7...0x1F4A7, .nature), (0x1F4A3...0x1F4A3, .objects), (0x1F4AB...0x1F4AD, .symbols),
        (0x1F4AF...0x1F4AF, .symbols), (0x1F4AE...0x1F4AE, .nature),

        // Animals & nature
        (0x2600...0x2604, .nature), (0x2614...0x2614, .nature), (0x2618...0x2618, .nature),
        (0x26A1...0x26A1, .nature), (0x26C4...0x26C8, .nature), (0x2728...0x2728, .nature),
        (0x2744...0x2744, .nature), (0x2B50...0x2B50, .nature),
        (0x1F300...0x1F30C, .nature), (0x1F30D...0x1F310, .travel), (0x1F311...0x1F321, .nature),
        (0x1F324...0x1F32C, .nature), (0x1F32D...0x1F32F, .food), (0x1F330...0x1F335, .nature),
        (0x1F336...0x1F336, .food), (0x1F337...0x1F344, .nature), (0x1F345...0x1F37F, .food),
        (0x1F400...0x1F43F, .nature), (0x1F490...0x1F490, .nature), (0x1F525...0x1F525, .nature),
        (0x1F54A...0x1F54A, .nature), (0x1F577...0x1F578, .nature), (0x1F980...0x1F9AE, .nature),
        (0x1FAB0...0x1FABF, .nature), (0x1FACE...0x1FACF, .nature), (0x1FAE0...0x1FAE8, .smileys),

        // Food & drink
        (0x2615...0x2615, .food), (0x1F942...0x1F943, .food), (0x1F950...0x1F96F, .food),
        (0x1F9C0...0x1F9CB, .food), (0x1FAD0...0x1FADF, .food),

        // Activity
        (0x26BD...0x26BE, .activity), (0x26F3...0x26F3, .activity), (0x26F8...0x26F8, .activity),
        (0x265F...0x265F, .activity), (0x1F004...0x1F004, .activity), (0x1F0CF...0x1F0CF, .activity),
        (0x1F380...0x1F39F, .activity), (0x1F3A0...0x1F3A2, .travel), (0x1F3A3...0x1F3CF, .activity),
        (0x1F3CD...0x1F3CE, .travel), (0x1F3D0...0x1F3D3, .activity), (0x1F3F8...0x1F3F9, .activity),
        (0x1F579...0x1F579, .activity), (0x1F6B4...0x1F6B5, .activity), (0x1F6F7...0x1F6F7, .activity),
        (0x1F6F9...0x1F6F9, .activity), (0x1F940...0x1F94F, .activity), (0x1F9E7...0x1F9E9, .activity),
        (0x1FA80...0x1FA8F, .activity),

        // Travel & places
        (0x2693...0x2693, .travel), (0x2708...0x2708, .travel), (0x231A...0x231B, .travel),
        (0x23F0...0x23F3, .travel), (0x26E9...0x26FA, .travel), (0x1F3D4...0x1F3F0, .travel),
        (0x1F488...0x1F488, .travel), (0x1F54B...0x1F54E, .travel), (0x1F550...0x1F567, .travel),
        (0x1F5FA...0x1F5FF, .travel), (0x1F680...0x1F6A8, .travel), (0x1F6AA...0x1F6AA, .objects),
        (0x1F6AB...0x1F6B3, .symbols), (0x1F6B7...0x1F6C5, .symbols), (0x1F6CB...0x1F6D2, .objects),
        (0x1F6D5...0x1F6DF, .travel), (0x1F6E0...0x1F6FF, .travel), (0x1F9F3...0x1F9F3, .travel),

        // Objects
        (0x2328...0x2328, .objects), (0x23CF...0x23CF, .symbols), (0x260E...0x260E, .objects),
        (0x2692...0x2699, .objects), (0x269B...0x269C, .symbols), (0x26B0...0x26B1, .objects),
        (0x2702...0x2702, .objects), (0x2709...0x2709, .objects), (0x270F...0x2712, .objects),
        (0x1F451...0x1F462, .objects), (0x1F489...0x1F48E, .objects), (0x1F4A1...0x1F4A1, .objects),
        (0x1F4B0...0x1F4FF, .objects), (0x1F50B...0x1F517, .objects), (0x1F526...0x1F52E, .objects),
        (0x1F56F...0x1F573, .objects), (0x1F576...0x1F576, .objects), (0x1F587...0x1F58D, .objects),
        (0x1F5A5...0x1F5F9, .objects), (0x1F97B...0x1F97F, .objects), (0x1F9E2...0x1F9E6, .objects),
        (0x1F9EA...0x1F9FF, .objects), (0x1FA70...0x1FA7F, .objects), (0x1FA90...0x1FAAF, .objects),

        // Flags drawn as single pictographs
        (0x1F3F3...0x1F3F4, .flags), (0x1F6A9...0x1F6A9, .flags),
    ]

    private static func category(of scalar: Unicode.Scalar) -> EmojiCategory {
        let v = scalar.value
        for (range, category) in table where range.contains(v) { return category }
        return .symbols
    }
}
