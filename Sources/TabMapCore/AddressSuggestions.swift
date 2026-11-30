import Foundation

/// One line in the list under the address field: an open tab to go to, a bookmark, or a page you have been to.
public struct AddressSuggestion: Equatable, Identifiable {
    public enum Source: Equatable {
        case openTab(TabID)
        case bookmark
        case history
    }

    public var url: URL
    public var title: String
    public var source: Source
    public var score: Double

    public var id: String {
        switch source {
        case .openTab(let tab): return "tab:" + tab.uuidString
        case .bookmark: return "bookmark:" + url.absoluteString
        case .history: return "history:" + url.absoluteString
        }
    }

    public init(url: URL, title: String, source: Source, score: Double) {
        self.url = url
        self.title = title
        self.source = source
        self.score = score
    }
}

/// Finds open tabs, bookmarks and visited pages for what is typed in the address field.
/// Every word typed has to appear somewhere in the title or the address, not only at the start.
public enum AddressSuggester {
    public static let defaultLimit = 8

    /// Lower-cased address without its scheme or "www.", as matched and shown.
    public static func plainAddress(_ url: URL) -> String {
        var s = url.absoluteString.lowercased()
        for scheme in ["https://", "http://"] where s.hasPrefix(scheme) { s.removeFirst(scheme.count) }
        if s.hasPrefix("www.") { s.removeFirst(4) }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// The words of a query, lower-cased; a typed "https://" or "www." is not part of what to look for.
    static func words(_ query: String) -> [String] {
        query.lowercased()
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .map { word -> String in
                var w = String(word)
                for scheme in ["https://", "http://"] where w.hasPrefix(scheme) { w.removeFirst(scheme.count) }
                if w.hasPrefix("www.") { w.removeFirst(4) }
                return w
            }
            .filter { !$0.isEmpty }
    }

    /// How well `words` fit a title and address: nil when any word is missing from both, otherwise
    /// a bonus that is larger for a match at the start of the site, of a word, or in the title.
    static func match(words: [String], title: String, address: String) -> Double? {
        let title = title.lowercased()
        var bonus = 0.0
        for word in words {
            let inAddress = address.range(of: word)
            let inTitle = title.range(of: word)
            guard inAddress != nil || inTitle != nil else { return nil }
            if address.hasPrefix(word) {
                bonus += 6
            } else if let r = inAddress, isWordStart(r.lowerBound, in: address) {
                bonus += 3
            } else if inAddress != nil {
                bonus += 1
            }
            if title.hasPrefix(word) {
                bonus += 4
            } else if let r = inTitle, isWordStart(r.lowerBound, in: title) {
                bonus += 2.5
            } else if inTitle != nil {
                bonus += 1
            }
        }
        return bonus
    }

    private static func isWordStart(_ index: String.Index, in s: String) -> Bool {
        guard index > s.startIndex else { return true }
        let before = s[s.index(before: index)]
        return !(before.isLetter || before.isNumber)
    }

    /// The best matches for `query`, best first, each address at most once. An open tab wins over a
    /// bookmark of the same page, and a bookmark over a plain visit.
    public static func suggestions(for query: String,
                                   tabs: [MapTab],
                                   activeTab: TabID?,
                                   bookmarks: [Bookmark],
                                   visits: VisitIndex,
                                   now: Date,
                                   limit: Int = defaultLimit) -> [AddressSuggestion] {
        let words = words(query)
        guard !words.isEmpty else { return [] }

        // How much each address has been used, to weigh open tabs and bookmarks too.
        func use(_ address: String) -> Double {
            guard let e = visits.entries[address] else { return 0 }
            return VisitIndex.score(e, now: now)
        }
        func usage(_ s: Double) -> Double { log2(1 + s) * 4 }

        var best: [String: AddressSuggestion] = [:]
        func offer(_ suggestion: AddressSuggestion, key: String) {
            if let held = best[key] {
                let rank: (AddressSuggestion.Source) -> Int = {
                    switch $0 { case .openTab: return 2; case .bookmark: return 1; case .history: return 0 }
                }
                if rank(suggestion.source) < rank(held.source) { return }
                if rank(suggestion.source) == rank(held.source), suggestion.score <= held.score { return }
            }
            best[key] = suggestion
        }

        for tab in tabs where !tab.isClosed && tab.id != activeTab {
            guard let url = tab.url, url.scheme != "about" else { continue }
            let address = plainAddress(url)
            guard let bonus = match(words: words, title: tab.title, address: address) else { continue }
            let key = VisitIndex.key(url) ?? address
            offer(AddressSuggestion(url: url, title: tab.displayTitle, source: .openTab(tab.id),
                                    score: 12 + bonus + usage(use(key))), key: key)
        }
        for mark in bookmarks where !mark.isGone {
            let address = plainAddress(mark.url)
            guard let bonus = match(words: words, title: mark.title, address: address) else { continue }
            let key = VisitIndex.key(mark.url) ?? address
            offer(AddressSuggestion(url: mark.url, title: mark.displayTitle, source: .bookmark,
                                    score: 8 + bonus + usage(use(key))), key: key)
        }
        for (key, entry) in visits.entries {
            // The key is the address already plain: cheap to test before anything else.
            guard let bonus = match(words: words, title: entry.title, address: key) else { continue }
            if let held = best[key], held.source != .history { continue }
            let title = entry.title.isEmpty ? key : entry.title
            offer(AddressSuggestion(url: entry.url, title: title, source: .history,
                                    score: bonus + usage(VisitIndex.score(entry, now: now))), key: key)
        }

        return best.values
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.url.absoluteString < $1.url.absoluteString }
            .prefix(limit)
            .map { $0 }
    }
}
