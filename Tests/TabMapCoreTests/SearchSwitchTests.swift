import XCTest
@testable import TabMapCore

final class SearchSwitchTests: XCTestCase {
    let google = "https://www.google.com/search?q=%s"

    func testReadsQueryFromGoogleResults() {
        let url = URL(string: "https://www.google.com/search?q=rust+async&oq=rust&sourceid=chrome")!
        XCTAssertEqual(SearchSwitch.query(in: url, searchTemplate: google), "rust async")
        let plus = URL(string: "https://www.google.com/search?q=c%2B%2B")!
        XCTAssertEqual(SearchSwitch.query(in: plus, searchTemplate: google), "c++")
        let spaced = URL(string: "https://google.com/search?q=rust%20async")!
        XCTAssertEqual(SearchSwitch.query(in: spaced, searchTemplate: google), "rust async")
    }

    func testIgnoresOtherPages() {
        let cases = [
            "https://www.google.com/",
            "https://www.google.com/search?q=",
            "https://www.google.com/maps/search/cafe",
            "https://www.google.com/search?q=cats&udm=2",
            "https://www.bing.com/search?q=cats",
            "https://mail.google.com/search?q=cats",
        ]
        for c in cases { XCTAssertNil(SearchSwitch.query(in: URL(string: c), searchTemplate: google), c) }
    }

    func testOtherEngines() {
        XCTAssertEqual(SearchSwitch.query(in: URL(string: "https://duckduckgo.com/?q=tea&ia=web"),
                                          searchTemplate: "https://duckduckgo.com/?q=%s"), "tea")
        XCTAssertEqual(SearchSwitch.query(in: URL(string: "https://kagi.com/search?q=tea"),
                                          searchTemplate: "https://kagi.com/search?q=%s"), "tea")
    }

    func testBuildsTargetURLs() {
        let yt = SearchSwitch.targets.first { $0.id == "youtube" }!
        XCTAssertEqual(SearchSwitch.url(for: yt, query: "lofi & chill")?.absoluteString,
                       "https://www.youtube.com/results?search_query=lofi%20%26%20chill")
        let maps = SearchSwitch.targets.first { $0.id == "maps" }!
        XCTAssertEqual(SearchSwitch.url(for: maps, query: "cafe/bar")?.absoluteString,
                       "https://www.google.com/maps/search/cafe%2Fbar")
        let gemini = SearchSwitch.targets.first { $0.id == "gemini" }!
        XCTAssertEqual(SearchSwitch.url(for: gemini, query: "why sky blue?")?.absoluteString,
                       "https://gemini.google.com/app#tabmap-q=why%20sky%20blue?")
    }

    func testMatchesOtherSitesResults() {
        let yt = SearchSwitch.match(URL(string: "https://www.youtube.com/results?search_query=lofi+beats"), searchTemplate: google)
        XCTAssertEqual(yt?.target.id, "youtube"); XCTAssertEqual(yt?.query, "lofi beats")
        let amazon = SearchSwitch.match(URL(string: "https://www.amazon.com/s?k=usb+c+hub&ref=nb_sb_noss"), searchTemplate: google)
        XCTAssertEqual(amazon?.target.id, "amazon"); XCTAssertEqual(amazon?.query, "usb c hub")
        let images = SearchSwitch.match(URL(string: "https://www.google.com/search?q=cats&udm=2"), searchTemplate: google)
        XCTAssertEqual(images?.target.id, "images")
        let engine = SearchSwitch.match(URL(string: "https://www.google.com/search?q=cats"), searchTemplate: google)
        XCTAssertEqual(engine?.target.id, "engine"); XCTAssertEqual(engine?.target.name, "Google")
        let maps = SearchSwitch.match(URL(string: "https://www.google.com/maps/search/coffee+near+me/@37.7,-122.4,14z"), searchTemplate: google)
        XCTAssertEqual(maps?.target.id, "maps"); XCTAssertEqual(maps?.query, "coffee near me")
        XCTAssertNil(SearchSwitch.match(URL(string: "https://chatgpt.com/?q=hello"), searchTemplate: google))
        XCTAssertNil(SearchSwitch.match(URL(string: "https://www.youtube.com/watch?v=abc"), searchTemplate: google))
    }

    func testBarPutsEngineFirstWithoutDuplicates() {
        let bar = SearchSwitch.bar(searchTemplate: google)
        XCTAssertEqual(bar.first?.id, "engine")
        XCTAssertEqual(bar.filter { $0.template == google }.count, 1)
        XCTAssertEqual(SearchSwitch.engine("https://duckduckgo.com/?q=%s").name, "DuckDuckGo")
    }

    func testTemplateFromPastedResultsPage() {
        XCTAssertEqual(SearchSwitch.template(from: "https://github.com/search?q=swift+ui&type=repositories", query: "swift ui"),
                       "https://github.com/search?q=%s&type=repositories")
        XCTAssertEqual(SearchSwitch.template(from: "https://www.etsy.com/search/mugs", query: "Mugs"),
                       "https://www.etsy.com/search/%s")
        XCTAssertEqual(SearchSwitch.template(from: "ebay.com/sch/i.html?_nkw=%s", query: nil), "https://ebay.com/sch/i.html?_nkw=%s")
        XCTAssertNil(SearchSwitch.template(from: "https://github.com/", query: "swift"))
        XCTAssertEqual(SearchSwitch.suggestedName(for: "https://www.github.com/search?q=%s"), "Github")
    }

    func testHiddenAndCustomSites() {
        var sites = SearchSwitch.targets
        sites[0].hidden = true
        sites.append(SearchSwitch.Target(id: "custom-1", name: "GitHub", template: "https://github.com/search?q=%s"))
        let bar = SearchSwitch.bar(searchTemplate: google, sites: sites)
        XCTAssertFalse(bar.contains { $0.id == sites[0].id })
        XCTAssertEqual(bar.last?.name, "GitHub")
        XCTAssertEqual(SearchSwitch.match(URL(string: "https://github.com/search?q=tabmap"), searchTemplate: google, sites: sites)?.query, "tabmap")
        let data = try! JSONEncoder().encode(sites)
        XCTAssertEqual(try! JSONDecoder().decode([SearchSwitch.Target].self, from: data), sites)
    }

    func testSuggestionsForTypedSite() {
        let sites = SearchSwitch.targets
        XCTAssertEqual(SearchSwitch.suggestions(for: "you", sites: sites).first?.id, "youtube")
        XCTAssertEqual(SearchSwitch.suggestions(for: "eba", sites: sites).first?.name, "eBay")
        XCTAssertEqual(SearchSwitch.suggestions(for: "overflow", sites: sites).first?.name, "Stack Overflow")
        XCTAssertTrue(SearchSwitch.suggestions(for: "ikea", sites: sites).isEmpty)
        XCTAssertEqual(SearchSwitch.guessHost("IKEA"), "ikea.com")
        XCTAssertEqual(SearchSwitch.guessHost("https://www.ikea.co.jp/ja"), "www.ikea.co.jp")
        XCTAssertNil(SearchSwitch.guessHost("what?"))
    }

    func testOpenSearch() {
        let html = #"<head><link rel="search" type="application/opensearchdescription+xml" href="/opensearch.xml" title="Shop"></head>"#
        XCTAssertEqual(SearchSwitch.openSearchLink(inHTML: html, base: URL(string: "https://shop.example/")!)?.absoluteString,
                       "https://shop.example/opensearch.xml")
        let xml = """
        <OpenSearchDescription><Url type="application/x-suggestions+json" template="https://shop.example/s.json?q={searchTerms}"/>
        <Url type="text/html" method="get" template="https://shop.example/search?q={searchTerms}&amp;page={startPage?}&amp;src=os"/></OpenSearchDescription>
        """
        XCTAssertEqual(SearchSwitch.openSearchTemplate(fromXML: xml), "https://shop.example/search?q=%s&src=os")
        XCTAssertEqual(SearchSwitch.siteSearch(host: "www.ikea.com", query: "chair", searchTemplate: google)?.absoluteString,
                       "https://www.google.com/search?q=site:ikea.com%20chair")
        XCTAssertEqual(SearchSwitch.boxSearch(host: "ikea.com", query: "red chair", fallback: nil)?.absoluteString,
                       "https://ikea.com/#tabmap-find=red%20chair&tabmap-else=")
    }

    func testHomePathFromVisits() {
        XCTAssertEqual(SearchSwitch.homePath(visited: ["ikea.com/jp/ja/p/chair-123", "ikea.com/jp/ja/", "ikea.com/jp/ja/cat/sofas"]), "/jp/ja/")
        XCTAssertEqual(SearchSwitch.homePath(visited: []), "/")
        XCTAssertEqual(SearchSwitch.homePath(visited: ["example.com/products/widget-2000"]), "/")
    }

    func testFormAndRegionFromHTML() {
        let jp = #"<form role="search" action="https://www.ikea.com/jp/ja/search/" class="x"><input id="ikea-search-input" type="search" placeholder="検索" name="q" role="combobox"></form>"#
        XCTAssertEqual(SearchSwitch.formTemplate(inHTML: jp, base: URL(string: "https://www.ikea.com/jp/ja/")!),
                       "https://www.ikea.com/jp/ja/search/?q=%s")
        let picker = #"<form><input type="search" id="region-picker-search-input" placeholder="Find online store"></form><a href="https://www.ikea.com/jp/en/">JP</a><a href="https://www.ikea.com/jp/ja/">日本</a><a href="/us/en/">US</a>"#
        XCTAssertNil(SearchSwitch.formTemplate(inHTML: picker, base: URL(string: "https://www.ikea.com/")!))
        XCTAssertEqual(SearchSwitch.regionLink(inHTML: picker, base: URL(string: "https://www.ikea.com/")!, region: "JP", language: "ja")?.absoluteString,
                       "https://www.ikea.com/jp/ja/")
        let shop = #"<form action="/search" method="get"><input type="hidden" name="ref" value="nav"><input name="q" type="text"></form>"#
        XCTAssertEqual(SearchSwitch.formTemplate(inHTML: shop, base: URL(string: "https://shop.example/")!), "https://shop.example/search?q=%s&ref=nav")
    }
}
