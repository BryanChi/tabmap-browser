import Foundation

/// The bar of other sites shown on the search engine's results page: the same query, one click away.
public enum SearchSwitch {
    /// A site the query can be sent to.
    public struct Target: Identifiable, Equatable, Codable, Sendable {
        public let id: String
        public var name: String
        /// Search URL with %s standing in for the query.
        public var template: String
        /// Sites with no search address get the query typed in by a script after the page loads.
        /// The query rides in the fragment (`#tabmap-q=`), which never leaves the Mac.
        public var fillsComposer: Bool
        /// Kept in the list but left out of the bar.
        public var hidden: Bool

        public init(id: String, name: String, template: String, fillsComposer: Bool = false, hidden: Bool = false) {
            self.id = id
            self.name = name
            self.template = template
            self.fillsComposer = fillsComposer
            self.hidden = hidden
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            name = try c.decode(String.self, forKey: .name)
            template = try c.decode(String.self, forKey: .template)
            fillsComposer = try c.decodeIfPresent(Bool.self, forKey: .fillsComposer) ?? false
            hidden = try c.decodeIfPresent(Bool.self, forKey: .hidden) ?? false
        }

        /// A chat site: its results page has no query in the address, so the bar is not shown there.
        var isChat: Bool { fillsComposer || SearchSwitch.chatIDs.contains(id) }

        public var host: String? { URL(string: template.replacingOccurrences(of: "%s", with: "x"))?.host }
    }

    /// Fragment key a composer-filling site reads its query from.
    public static let fragmentKey = "tabmap-q"

    public static let targets: [Target] = [
        Target(id: "youtube", name: "YouTube", template: "https://www.youtube.com/results?search_query=%s"),
        Target(id: "amazon", name: "Amazon", template: "https://www.amazon.com/s?k=%s"),
        Target(id: "gemini", name: "Gemini", template: "https://gemini.google.com/app", fillsComposer: true),
        Target(id: "chatgpt", name: "ChatGPT", template: "https://chatgpt.com/?q=%s"),
        Target(id: "claude", name: "Claude", template: "https://claude.ai/new?q=%s"),
        Target(id: "perplexity", name: "Perplexity", template: "https://www.perplexity.ai/search?q=%s"),
        Target(id: "maps", name: "Maps", template: "https://www.google.com/maps/search/%s"),
        Target(id: "images", name: "Images", template: "https://www.google.com/search?udm=2&q=%s"),
        Target(id: "reddit", name: "Reddit", template: "https://www.reddit.com/search/?q=%s"),
        Target(id: "wikipedia", name: "Wikipedia", template: "https://en.wikipedia.org/w/index.php?search=%s"),
    ]

    /// Sites that are chats, not results pages: the query is gone from the address once sent.
    static let chatIDs: Set<String> = ["gemini", "chatgpt", "claude"]

    /// The search engine as a target of its own, named after its site ("Google", "DuckDuckGo").
    public static func engine(_ searchTemplate: String) -> Target {
        let host = URLComponents(string: searchTemplate.replacingOccurrences(of: "%s", with: "x"))?.host ?? ""
        let known = ["google": "Google", "duckduckgo": "DuckDuckGo", "bing": "Bing", "kagi": "Kagi",
                     "ecosia": "Ecosia", "brave": "Brave", "startpage": "Startpage", "yahoo": "Yahoo"]
        let parts = bare(host).split(separator: ".").map(String.init)
        let name = parts.compactMap { known[$0] }.first ?? (parts.first?.capitalized ?? "Search")
        return Target(id: "engine", name: name, template: searchTemplate)
    }

    /// Every site in the bar, the engine first. Hidden sites and one with the engine's own address are left out.
    public static func bar(searchTemplate: String, sites: [Target] = targets) -> [Target] {
        [engine(searchTemplate)] + sites.filter { !$0.hidden && $0.template != searchTemplate }
    }

    /// The results page `url` is showing: the site it belongs to and the query.
    /// Nil on anything that is not a results page of the engine or of a site in the list.
    public static func match(_ url: URL?, searchTemplate: String, sites: [Target] = targets) -> (target: Target, query: String)? {
        let all = [engine(searchTemplate)] + sites.filter { $0.template != searchTemplate }
        for target in all where !target.isChat {
            if let q = query(in: url, template: target.template) { return (target, q) }
        }
        return nil
    }

    /// The query on `url` if it is a results page of the engine `searchTemplate` describes, else nil.
    public static func query(in url: URL?, searchTemplate: String) -> String? {
        query(in: url, template: searchTemplate)
    }

    /// The query on `url` if it is a page `template` makes. Matches host (ignoring "www."), path,
    /// and every fixed parameter of the template; the query must be present and not blank.
    /// Templates with %s in the path ("/maps/search/%s") match on that prefix.
    static func query(in url: URL?, template: String) -> String? {
        let mark = "__TABMAP_Q__"
        guard let url, let page = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let engine = URLComponents(string: template.replacingOccurrences(of: "%s", with: mark)),
              let pageHost = page.host, let engineHost = engine.host,
              bare(pageHost) == bare(engineHost) else { return nil }
        let pagePath = page.path.isEmpty ? "/" : page.path
        let enginePath = engine.path.isEmpty ? "/" : engine.path
        if let r = enginePath.range(of: mark) {
            let prefix = String(enginePath[..<r.lowerBound])
            guard page.percentEncodedPath.hasPrefix(prefix) else { return nil }
            let rest = page.percentEncodedPath.dropFirst(prefix.count)
            guard let first = rest.split(separator: "/").first,
                  let value = String(first).replacingOccurrences(of: "+", with: " ").removingPercentEncoding?
                      .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value
        }
        guard pagePath == enginePath || pagePath == enginePath + "/" || pagePath + "/" == enginePath else { return nil }
        // Form encoding: "+" is a space, "%2B" a plus.
        let pageItems = (page.percentEncodedQueryItems ?? []).map {
            URLQueryItem(name: $0.name.removingPercentEncoding ?? $0.name,
                         value: $0.value.map { $0.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? $0 })
        }
        let engineItems = engine.queryItems ?? []
        var queryName: String?
        for item in engineItems {
            if item.value?.contains(mark) == true {
                queryName = item.name
            } else if !pageItems.contains(where: { $0.name == item.name && $0.value == item.value }) {
                return nil
            }
        }
        guard let queryName,
              let value = pageItems.first(where: { $0.name == queryName })?.value?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        // Google Images is Google's results page with udm=2; a plain search template must not claim it.
        let modes: Set<String> = ["tbm", "udm"]
        if pageItems.contains(where: { modes.contains($0.name) }) && !engineItems.contains(where: { modes.contains($0.name) }) {
            return nil
        }
        return value
    }

    /// Where `target` shows `query`.
    public static func url(for target: Target, query: String) -> URL? {
        if target.fillsComposer {
            var allowed = CharacterSet.urlFragmentAllowed
            allowed.remove(charactersIn: "&=+#")
            let encoded = query.addingPercentEncoding(withAllowedCharacters: allowed) ?? query
            return URL(string: target.template + "#\(fragmentKey)=" + encoded)
        }
        var allowed = target.template.contains("/%s") ? CharacterSet.urlPathAllowed : CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+#?/")
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: target.template.replacingOccurrences(of: "%s", with: encoded))
    }

    /// A search address for a new site, from what was typed or pasted. Either it already has %s,
    /// or it is a results page for `query` (the search you are on), whose query becomes %s.
    /// Nil when neither is true.
    public static func template(from input: String, query: String?) -> String? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "https://" + text }
        if text.contains("%s") { return URL(string: text.replacingOccurrences(of: "%s", with: "x"))?.host == nil ? nil : text }
        guard let query, !query.isEmpty, var parts = URLComponents(string: text), parts.host != nil else { return nil }
        let wanted = query.lowercased()
        let decode: (String) -> String = { ($0.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? $0).lowercased() }
        let mark = "__TABMAP_Q__"
        if var items = parts.percentEncodedQueryItems,
           let i = items.firstIndex(where: { $0.value.map(decode) == wanted }) {
            items[i].value = mark
            parts.percentEncodedQueryItems = items
            return parts.string?.replacingOccurrences(of: mark, with: "%s")
        }
        var segments = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if let i = segments.firstIndex(where: { decode($0) == wanted }) {
            segments[i] = mark
            parts.percentEncodedPath = segments.joined(separator: "/")
            return parts.string?.replacingOccurrences(of: mark, with: "%s")
        }
        return nil
    }

    /// A name for a new site from its address: "github.com" → "Github".
    public static func suggestedName(for template: String) -> String {
        let host = URLComponents(string: template.replacingOccurrences(of: "%s", with: "x"))?.host ?? ""
        let parts = bare(host).split(separator: ".")
        let main = parts.count >= 2 ? parts[parts.count - 2] : (parts.first ?? "Site")
        return main.prefix(1).uppercased() + main.dropFirst()
    }

    // MARK: Any site, by name

    /// Fragment key the site-search script reads: fill the site's own search box with this query.
    public static let findKey = "tabmap-find"
    /// Fragment key for where to go when the page has no search box (the engine, with site:).
    public static let elseKey = "tabmap-else"
    /// Fragment keys for the region and language a country picker should choose ("jp", "ja").
    public static let regionKey = "tabmap-region"
    public static let languageKey = "tabmap-lang"

    /// Well-known sites whose search address does not depend on the country you are in.
    /// Typed site names are looked up here after the bar's own sites and the ones already learned.
    public static let catalog: [Target] = [
        ("ebay", "eBay", "https://www.ebay.com/sch/i.html?_nkw=%s"),
        ("etsy", "Etsy", "https://www.etsy.com/search?q=%s"),
        ("github", "GitHub", "https://github.com/search?q=%s"),
        ("stackoverflow", "Stack Overflow", "https://stackoverflow.com/search?q=%s"),
        ("x", "X", "https://x.com/search?q=%s"),
        ("pinterest", "Pinterest", "https://www.pinterest.com/search/pins/?q=%s"),
        ("imdb", "IMDb", "https://www.imdb.com/find/?q=%s"),
        ("spotify", "Spotify", "https://open.spotify.com/search/%s"),
        ("walmart", "Walmart", "https://www.walmart.com/search?q=%s"),
        ("target", "Target", "https://www.target.com/s?searchTerm=%s"),
        ("bestbuy", "Best Buy", "https://www.bestbuy.com/site/searchpage.jsp?st=%s"),
        ("aliexpress", "AliExpress", "https://www.aliexpress.com/wholesale?SearchText=%s"),
        ("tiktok", "TikTok", "https://www.tiktok.com/search?q=%s"),
        ("twitch", "Twitch", "https://www.twitch.tv/search?term=%s"),
        ("soundcloud", "SoundCloud", "https://soundcloud.com/search?q=%s"),
        ("unsplash", "Unsplash", "https://unsplash.com/s/photos/%s"),
        ("yelp", "Yelp", "https://www.yelp.com/search?find_desc=%s"),
        ("quora", "Quora", "https://www.quora.com/search?q=%s"),
        ("medium", "Medium", "https://medium.com/search?q=%s"),
        ("npm", "npm", "https://www.npmjs.com/search?q=%s"),
        ("mdn", "MDN", "https://developer.mozilla.org/search?q=%s"),
        ("hackernews", "Hacker News", "https://hn.algolia.com/?q=%s"),
        ("scholar", "Google Scholar", "https://scholar.google.com/scholar?q=%s"),
        ("news", "Google News", "https://news.google.com/search?q=%s"),
        ("bing", "Bing", "https://www.bing.com/search?q=%s"),
        ("duckduckgo", "DuckDuckGo", "https://duckduckgo.com/?q=%s"),
        ("rakuten", "Rakuten", "https://search.rakuten.co.jp/search/mall/%s/"),
    ].map { Target(id: "catalog-" + $0.0, name: $0.1, template: $0.2) }

    /// Sites whose name or address starts with (or contains a word starting with) what was typed,
    /// best first: the bar's sites, then learned ones, then the catalog. One per address.
    public static func suggestions(for input: String, sites: [Target], learned: [Target] = [], limit: Int = 6) -> [Target] {
        let typed = input.trimmingCharacters(in: .whitespaces).lowercased()
        guard !typed.isEmpty else { return Array(sites.filter { !$0.isChat }.prefix(limit)) }
        func score(_ t: Target) -> Int? {
            let name = t.name.lowercased()
            let host = bare(t.host ?? "")
            if name == typed || host.hasPrefix(typed + ".") { return 0 }
            if name.hasPrefix(typed) || host.hasPrefix(typed) { return 1 }
            if name.split(separator: " ").contains(where: { $0.hasPrefix(typed) }) { return 2 }
            if typed.count >= 3, name.contains(typed) || host.contains(typed) { return 3 }
            return nil
        }
        var seen = Set<String>()
        var found: [(Int, Int, Target)] = []
        for (order, t) in (sites + learned + catalog).enumerated() {
            guard let s = score(t), seen.insert(t.template).inserted else { continue }
            found.append((s, order, t))
        }
        return found.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.prefix(limit).map(\.2)
    }

    /// The site a typed name most likely means: "ikea" → "ikea.com", "ikea.co.jp" as typed.
    /// Nil for anything that can't be a host name.
    public static func guessHost(_ input: String) -> String? {
        var text = input.trimmingCharacters(in: .whitespaces).lowercased()
        if let r = text.range(of: "://") { text = String(text[r.upperBound...]) }
        if let slash = text.firstIndex(of: "/") { text = String(text[..<slash]) }
        text = text.replacingOccurrences(of: " ", with: "")
        guard !text.isEmpty, text.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) else { return nil }
        return text.contains(".") ? text : text + ".com"
    }

    /// The OpenSearch description a page points to (`<link rel="search" type="application/opensearchdescription+xml">`),
    /// resolved against the page's address.
    public static func openSearchLink(inHTML html: String, base: URL) -> URL? {
        let tags = html.components(separatedBy: "<link").dropFirst().map { $0.prefix { $0 != ">" } }
        for tag in tags {
            let t = tag.lowercased()
            guard t.contains("opensearchdescription"), let href = attribute("href", in: String(tag)) else { continue }
            return URL(string: href.replacingOccurrences(of: "&amp;", with: "&"), relativeTo: base)?.absoluteURL
        }
        return nil
    }

    /// The results-page address in an OpenSearch description, with %s for the query.
    /// Optional parameters (`{startPage?}`) are dropped; other placeholders are given plain defaults.
    public static func openSearchTemplate(fromXML xml: String) -> String? {
        let urls = xml.components(separatedBy: "<Url").dropFirst().map { String($0.prefix { $0 != ">" }) }
        let html = urls.first { ($0.lowercased().contains("text/html")) } ?? urls.first { !$0.lowercased().contains("suggestions") && !$0.lowercased().contains("json") }
        guard let tag = html, var template = attribute("template", in: tag) else { return nil }
        template = template.replacingOccurrences(of: "&amp;", with: "&")
        guard template.contains("{searchTerms}") else { return nil }
        template = template.replacingOccurrences(of: "{searchTerms}", with: "%s")
        // Drop optional parameters entirely, fill the required ones.
        if var parts = URLComponents(string: template.replacingOccurrences(of: "%s", with: "__TABMAP_Q__")) {
            parts.queryItems = parts.queryItems?.filter { !($0.value ?? "").hasSuffix("?}") }
            if let s = parts.string { template = s.replacingOccurrences(of: "__TABMAP_Q__", with: "%s") }
        }
        let defaults = ["{startIndex}": "1", "{startPage}": "1", "{count}": "20", "{language}": "*",
                        "{inputEncoding}": "UTF-8", "{outputEncoding}": "UTF-8"]
        for (k, v) in defaults { template = template.replacingOccurrences(of: k, with: v) }
        guard !template.contains("{"), let host = URL(string: template.replacingOccurrences(of: "%s", with: "x"))?.host, !host.isEmpty
        else { return nil }
        return template
    }

    /// The engine's results for `query` limited to `host` (`site:ikea.com chair`).
    public static func siteSearch(host: String, query: String, searchTemplate: String) -> URL? {
        url(for: Target(id: "engine", name: "", template: searchTemplate), query: "site:\(bare(host)) \(query)")
    }

    /// Opens `host`'s home page and has the site-search script type `query` into its own search
    /// box; with no box there, it goes on to `fallback`. Both ride in the fragment.
    /// `path` is where on the site to start (a regional home page such as "/jp/ja/").
    /// `region` and `language` let the script get past a country picker (IKEA's home page).
    public static func boxSearch(host: String, path: String = "/", query: String, fallback: URL?,
                                 region: String? = nil, language: String? = nil) -> URL? {
        var allowed = CharacterSet.urlFragmentAllowed
        allowed.remove(charactersIn: "&=+#")
        let q = query.addingPercentEncoding(withAllowedCharacters: allowed) ?? query
        let f = fallback?.absoluteString.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        let start = path.hasPrefix("/") ? path : "/" + path
        var fragment = "\(findKey)=\(q)&\(elseKey)=\(f)"
        if let region, !region.isEmpty { fragment += "&\(regionKey)=\(region.lowercased())" }
        if let language, !language.isEmpty { fragment += "&\(languageKey)=\(language.lowercased())" }
        return URL(string: "https://\(host)\(start)#\(fragment)")
    }

    /// A search address read straight from a page's HTML: the GET form that holds its search box
    /// (`<form action="/search"><input type="search" name="q">`), as action?name=%s. Store finders,
    /// country pickers and newsletter boxes are skipped.
    public static func formTemplate(inHTML html: String, base: URL) -> String? {
        let skip = ["country", "region", "store", "location", "language", "postal", "zip", "address", "newsletter", "email", "店舗", "地域"]
        for chunk in html.components(separatedBy: "<form").dropFirst() {
            let formTag = String(chunk.prefix { $0 != ">" })
            let method = attribute("method", in: formTag)?.lowercased() ?? "get"
            guard method == "get", let body = chunk.components(separatedBy: "</form").first else { continue }
            let inputs = body.components(separatedBy: "<input").dropFirst().map { String($0.prefix { $0 != ">" }) }
            for input in inputs {
                let lower = input.lowercased()
                guard let name = attribute("name", in: input), !name.isEmpty else { continue }
                let type = attribute("type", in: input)?.lowercased() ?? "text"
                guard type == "search" || type == "text" else { continue }
                let label = [name, attribute("id", in: input), attribute("placeholder", in: input),
                             attribute("aria-label", in: input)].compactMap { $0?.lowercased() }.joined(separator: " ")
                let searchy = type == "search" || ["q", "query", "search", "k", "keyword", "keywords", "s", "term"].contains(name.lowercased())
                    || label.contains("search") || label.contains("検索") || formTag.lowercased().contains("search")
                guard searchy, !skip.contains(where: { label.contains($0) }), !lower.contains("hidden") else { continue }
                let action = attribute("action", in: formTag)?.replacingOccurrences(of: "&amp;", with: "&") ?? base.absoluteString
                guard var parts = URLComponents(url: URL(string: action, relativeTo: base)?.absoluteURL ?? base, resolvingAgainstBaseURL: false),
                      parts.scheme?.hasPrefix("http") == true else { continue }
                parts.fragment = nil
                // Hidden fields the form always sends (a category, a source tag) go along.
                var items = inputs.compactMap { tag -> URLQueryItem? in
                    guard attribute("type", in: tag)?.lowercased() == "hidden", let n = attribute("name", in: tag) else { return nil }
                    return URLQueryItem(name: n, value: attribute("value", in: tag) ?? "")
                }
                items.insert(URLQueryItem(name: name, value: "__TABMAP_Q__"), at: 0)
                parts.queryItems = items
                return parts.string?.replacingOccurrences(of: "__TABMAP_Q__", with: "%s")
            }
        }
        return nil
    }

    /// On a country picker, the link to this country's part of the site ("/jp/ja/" for region jp,
    /// language ja), preferring one in your language. Same site only.
    public static func regionLink(inHTML html: String, base: URL, region: String, language: String?) -> URL? {
        let r = region.lowercased(), l = (language ?? "").lowercased()
        let site = bare(base.host ?? "")
        var best: (Int, URL)?
        for chunk in html.components(separatedBy: "href=").dropFirst() {
            guard let quote = chunk.first, quote == "\"" || quote == "'" else { continue }
            let href = String(chunk.dropFirst().prefix { $0 != quote }).replacingOccurrences(of: "&amp;", with: "&")
            guard let url = URL(string: href, relativeTo: base)?.absoluteURL, let host = url.host,
                  bare(host).hasSuffix(site) || site.hasSuffix(bare(host)) else { continue }
            let path = url.path.lowercased()
            let score: Int
            if !l.isEmpty && (path.hasPrefix("/\(r)/\(l)") || path.hasPrefix("/\(l)-\(r)") || path.hasPrefix("/\(r)-\(l)")) { score = 0 }
            else if path == "/\(r)" || path.hasPrefix("/\(r)/") { score = 1 }
            else { continue }
            if best == nil || score < best!.0 { best = (score, url) }
        }
        return best?.1
    }

    /// Where to start on a site from addresses visited there (keys like "ikea.com/jp/ja/products/…"):
    /// the leading short, locale-like path parts of the most common start ("/jp/ja/"), or "/".
    public static func homePath(visited keys: [String]) -> String {
        var counts: [String: Int] = [:]
        for key in keys {
            let path = key.drop { $0 != "/" }.prefix { $0 != "?" && $0 != "#" }
            let parts = path.split(separator: "/").prefix(2).prefix { $0.count <= 5 && $0.allSatisfy { $0.isLetter || $0 == "-" || $0 == "_" } }
            counts["/" + parts.map { $0 + "/" }.joined(), default: 0] += 1
        }
        return counts.max { $0.value != $1.value ? $0.value < $1.value : $0.key.count < $1.key.count }?.key ?? "/"
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        for quote in ["\"", "'"] {
            let lower = tag.lowercased()
            guard let r = lower.range(of: name + "=" + quote) else { continue }
            let start = r.upperBound
            guard let end = tag[start...].firstIndex(of: Character(quote)) else { continue }
            return String(tag[start..<end])
        }
        return nil
    }

    private static func bare(_ host: String) -> String {
        let h = host.lowercased()
        return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
    }
}
