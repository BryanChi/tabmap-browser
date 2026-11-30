import XCTest
@testable import TabMapCore

final class ExtensionSourcesTests: XCTestCase {
    private let ublockLite = "ddkjiahejlhfcafbddmgiahcphecmpfh"

    func testParsesChromeWebStoreLinks() {
        XCTAssertEqual(ExtensionStoreLink.parse("https://chromewebstore.google.com/detail/ublock-origin-lite/\(ublockLite)"),
                       ExtensionStoreLink(store: .chrome, id: ublockLite))
        XCTAssertEqual(ExtensionStoreLink.parse("https://chromewebstore.google.com/detail/\(ublockLite)?hl=en"),
                       ExtensionStoreLink(store: .chrome, id: ublockLite))
        XCTAssertEqual(ExtensionStoreLink.parse("https://chrome.google.com/webstore/detail/dark-reader/eimadpbcbfnmbkopoojfekhnkhdbieeh"),
                       ExtensionStoreLink(store: .chrome, id: "eimadpbcbfnmbkopoojfekhnkhdbieeh"))
        XCTAssertEqual(ExtensionStoreLink.parse("chromewebstore.google.com/detail/x/\(ublockLite)"),
                       ExtensionStoreLink(store: .chrome, id: ublockLite))
        XCTAssertEqual(ExtensionStoreLink.parse("  \(ublockLite) "), ExtensionStoreLink(store: .chrome, id: ublockLite))
    }

    func testParsesEdgeAndFirefoxLinks() {
        XCTAssertEqual(ExtensionStoreLink.parse("https://microsoftedge.microsoft.com/addons/detail/ublock-origin/odfafepnkmbhccpbejgmiehpchacaeak"),
                       ExtensionStoreLink(store: .edge, id: "odfafepnkmbhccpbejgmiehpchacaeak"))
        XCTAssertEqual(ExtensionStoreLink.parse("https://addons.mozilla.org/en-US/firefox/addon/darkreader/"),
                       ExtensionStoreLink(store: .firefox, id: "darkreader"))
        XCTAssertEqual(ExtensionStoreLink.parse("https://addons.mozilla.org/firefox/addon/ublock-origin/?utm_source=x"),
                       ExtensionStoreLink(store: .firefox, id: "ublock-origin"))
    }

    func testRejectsOtherLinks() {
        XCTAssertNil(ExtensionStoreLink.parse("https://chromewebstore.google.com/category/extensions"))
        XCTAssertNil(ExtensionStoreLink.parse("https://example.com/detail/\(ublockLite)"))
        XCTAssertNil(ExtensionStoreLink.parse("https://addons.mozilla.org/en-US/firefox/"))
        XCTAssertNil(ExtensionStoreLink.parse("not a link"))
        XCTAssertNil(ExtensionStoreLink.parse("abcdefghijklmnopqrstuvwxyzabcdef"))  // q-z aren't ID letters
    }

    func testPackageURLs() {
        let chrome = ExtensionStoreLink(store: .chrome, id: ublockLite).packageURL()!.absoluteString
        XCTAssertTrue(chrome.hasPrefix("https://clients2.google.com/service/update2/crx?"))
        XCTAssertTrue(chrome.contains("id%3D\(ublockLite)%26uc"))
        XCTAssertEqual(ExtensionStoreLink(store: .firefox, id: "darkreader").packageURL()?.absoluteString,
                       "https://addons.mozilla.org/api/v5/addons/addon/darkreader/")
    }

    func testFirefoxDownloadURLFromAPI() {
        let v5 = #"{"current_version":{"file":{"url":"https://addons.mozilla.org/firefox/downloads/file/1/a.xpi"}}}"#
        XCTAssertEqual(ExtensionStoreLink.firefoxDownloadURL(fromAPIResponse: Data(v5.utf8))?.absoluteString,
                       "https://addons.mozilla.org/firefox/downloads/file/1/a.xpi")
        let old = #"{"current_version":{"files":[{"url":"https://x/b.xpi"}]}}"#
        XCTAssertEqual(ExtensionStoreLink.firefoxDownloadURL(fromAPIResponse: Data(old.utf8))?.absoluteString, "https://x/b.xpi")
        XCTAssertNil(ExtensionStoreLink.firefoxDownloadURL(fromAPIResponse: Data("{}".utf8)))
    }

    private func le(_ v: UInt32) -> [UInt8] { [UInt8(v & 0xff), UInt8(v >> 8 & 0xff), UInt8(v >> 16 & 0xff), UInt8(v >> 24)] }
    private let zip: [UInt8] = [0x50, 0x4B, 0x03, 0x04, 1, 2, 3]

    func testStripsCRX3Header() throws {
        let header: [UInt8] = [9, 9, 9, 9, 9]
        let crx = Data(Array("Cr24".utf8) + le(3) + le(UInt32(header.count)) + header + zip)
        XCTAssertEqual(ExtensionPackage.kind(of: crx), .crx)
        XCTAssertEqual(try ExtensionPackage.zipPayload(of: crx), Data(zip))
    }

    func testStripsCRX2Header() throws {
        let key: [UInt8] = [1, 2, 3]
        let sig: [UInt8] = [4, 5]
        let crx = Data(Array("Cr24".utf8) + le(2) + le(3) + le(2) + key + sig + zip)
        XCTAssertEqual(try ExtensionPackage.zipPayload(of: crx), Data(zip))
    }

    func testZipPassesThroughAndJunkIsRejected() {
        XCTAssertEqual(try ExtensionPackage.zipPayload(of: Data(zip)), Data(zip))
        XCTAssertThrowsError(try ExtensionPackage.zipPayload(of: Data("<html>".utf8)))
        let truncated = Data(Array("Cr24".utf8) + le(3) + le(500) + zip)
        XCTAssertThrowsError(try ExtensionPackage.zipPayload(of: truncated))
        let future = Data(Array("Cr24".utf8) + le(9) + le(0) + zip)
        XCTAssertThrowsError(try ExtensionPackage.zipPayload(of: future))
    }

    func testFindsManifestInWrappingFolder() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let inner = base.appendingPathComponent("my-extension")
        try fm.createDirectory(at: inner, withIntermediateDirectories: true)
        try fm.createDirectory(at: base.appendingPathComponent("__MACOSX"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: inner.appendingPathComponent("manifest.json"))
        XCTAssertEqual(ExtensionPackage.manifestRoot(in: base)?.standardizedFileURL, inner.standardizedFileURL)
        XCTAssertEqual(ExtensionPackage.manifestRoot(in: inner)?.standardizedFileURL, inner.standardizedFileURL)
        XCTAssertNil(ExtensionPackage.manifestRoot(in: base.appendingPathComponent("__MACOSX")))
    }

    func testManifestLimitations() {
        let manifest: [String: Any] = [
            "permissions": ["storage", "webRequest", "webRequestBlocking", "nativeMessaging"],
            "side_panel": ["default_path": "panel.html"],
        ]
        let notes = ManifestCheck.limitations(of: manifest)
        XCTAssertEqual(notes.count, 3)
        XCTAssertTrue(notes[0].contains("blocking web requests"))
        XCTAssertTrue(notes.contains { $0.contains("side panel") })
        XCTAssertTrue(ManifestCheck.limitations(of: ["permissions": ["storage", "tabs"]]).isEmpty)
    }

    func testInstalledExtensionRoundTrips() throws {
        let record = InstalledExtension(kind: .package, path: "/x", name: "Dark Reader", version: "4.9",
                                        store: .chrome, storeID: "eimadpbcbfnmbkopoojfekhnkhdbieeh")
        let back = try JSONDecoder().decode(InstalledExtension.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(back, record)
        XCTAssertEqual(back.storeLink, ExtensionStoreLink(store: .chrome, id: "eimadpbcbfnmbkopoojfekhnkhdbieeh"))
    }
}
