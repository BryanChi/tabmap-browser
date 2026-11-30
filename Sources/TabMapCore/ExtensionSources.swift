import Foundation

/// Where a browser extension can come from, and how to turn what was downloaded into a plain folder
/// WebKit can load. Pure Foundation so it can be unit tested; the app does the downloading and unzipping.

/// An extension store page (or a bare Chrome extension ID) the user pasted or is looking at.
public struct ExtensionStoreLink: Equatable {
    public enum Store: String, Codable, Equatable {
        case chrome, edge, firefox

        public var name: String {
            switch self {
            case .chrome: return "Chrome Web Store"
            case .edge: return "Microsoft Edge Add-ons"
            case .firefox: return "Firefox Add-ons"
            }
        }
    }

    public let store: Store
    /// A 32-letter extension ID for Chrome and Edge; the add-on's slug (or numeric ID) for Firefox.
    public let id: String

    public init(store: Store, id: String) {
        self.store = store
        self.id = id
    }

    /// Chrome and Edge extension IDs: 32 letters from a to p.
    public static func isChromiumID(_ s: String) -> Bool {
        s.count == 32 && s.allSatisfy { ("a"..."p").contains($0) }
    }

    /// Recognises store detail pages:
    ///   chromewebstore.google.com/detail/<name>/<id>, chrome.google.com/webstore/detail/<name>/<id>
    ///   microsoftedge.microsoft.com/addons/detail/<name>/<id>
    ///   addons.mozilla.org/<locale>/firefox/addon/<slug>/
    /// and a bare 32-letter ID (taken as Chrome).
    public static func parse(_ text: String) -> ExtensionStoreLink? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isChromiumID(trimmed) { return ExtensionStoreLink(store: .chrome, id: trimmed) }
        var candidate = trimmed
        if !candidate.contains("://") { candidate = "https://" + candidate }
        guard let url = URL(string: candidate), let host = url.host?.lowercased() else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }

        switch host {
        case "chromewebstore.google.com", "chrome.google.com", "microsoftedge.microsoft.com":
            guard let detail = parts.firstIndex(of: "detail") else { return nil }
            // The ID is the first 32-letter component after "detail" (the name before it is optional).
            guard let id = parts[(detail + 1)...].first(where: isChromiumID) else { return nil }
            if host == "chrome.google.com", parts.first != "webstore" { return nil }
            if host == "microsoftedge.microsoft.com", parts.first != "addons" { return nil }
            return ExtensionStoreLink(store: host == "microsoftedge.microsoft.com" ? .edge : .chrome, id: id)
        case "addons.mozilla.org":
            guard let addon = parts.firstIndex(of: "addon"), addon + 1 < parts.count else { return nil }
            let slug = parts[addon + 1]
            guard !slug.isEmpty else { return nil }
            return ExtensionStoreLink(store: .firefox, id: slug)
        default:
            return nil
        }
    }

    /// Where the package itself comes from. Chrome and Edge redirect straight to a .crx; Firefox needs
    /// a call to the add-ons API first (see `firefoxDownloadURL(fromAPIResponse:)`).
    public func packageURL(chromeVersion: String = "140.0.0.0") -> URL? {
        switch store {
        case .chrome:
            return URL(string: "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=\(chromeVersion)&acceptformat=crx2,crx3&x=id%3D\(id)%26uc")
        case .edge:
            return URL(string: "https://edge.microsoft.com/extensionwebstorebase/v1/crx?response=redirect&x=id%3D\(id)%26installsource%3Dondemand%26uc")
        case .firefox:
            let slug = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
            return URL(string: "https://addons.mozilla.org/api/v5/addons/addon/\(slug)/")
        }
    }

    /// The .xpi address from the Firefox add-ons API answer for one add-on.
    public static func firefoxDownloadURL(fromAPIResponse data: Data) -> URL? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = object["current_version"] as? [String: Any] else { return nil }
        if let file = version["file"] as? [String: Any], let url = file["url"] as? String {
            return URL(string: url)
        }
        // Older API versions listed several files.
        if let files = version["files"] as? [[String: Any]], let url = files.first?["url"] as? String {
            return URL(string: url)
        }
        return nil
    }

    /// The store page, for showing where an installed extension came from.
    public var pageURL: URL? {
        switch store {
        case .chrome: return URL(string: "https://chromewebstore.google.com/detail/\(id)")
        case .edge: return URL(string: "https://microsoftedge.microsoft.com/addons/detail/\(id)")
        case .firefox: return URL(string: "https://addons.mozilla.org/firefox/addon/\(id)/")
        }
    }
}

/// Extension packages: Chrome's .crx is a small header followed by a zip; Firefox's .xpi is a zip.
public enum ExtensionPackage {
    public enum Kind: Equatable { case crx, zip, unknown }

    public enum Failure: Error, Equatable {
        case notAPackage
        case truncated
        case unsupportedCRXVersion(UInt32)
    }

    public static func kind(of data: Data) -> Kind {
        let magic = [UInt8](data.prefix(4))
        if magic == [0x43, 0x72, 0x32, 0x34] { return .crx }        // "Cr24"
        if magic == [0x50, 0x4B, 0x03, 0x04] { return .zip }        // "PK\3\4"
        if magic == [0x50, 0x4B, 0x05, 0x06] { return .zip }        // empty zip
        return .unknown
    }

    /// The zip inside a package: the bytes after a CRX header, or the data itself for a zip.
    public static func zipPayload(of data: Data) throws -> Data {
        switch kind(of: data) {
        case .zip:
            return data
        case .unknown:
            throw Failure.notAPackage
        case .crx:
            let bytes = [UInt8](data)
            func u32(_ at: Int) throws -> UInt32 {
                guard at + 4 <= bytes.count else { throw Failure.truncated }
                return UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
            }
            let version = try u32(4)
            let start: Int
            switch version {
            case 3:
                start = 12 + Int(try u32(8))
            case 2:
                start = 16 + Int(try u32(8)) + Int(try u32(12))
            default:
                throw Failure.unsupportedCRXVersion(version)
            }
            guard start < bytes.count else { throw Failure.truncated }
            let payload = data.subdata(in: data.startIndex + start ..< data.endIndex)
            guard kind(of: payload) == .zip else { throw Failure.notAPackage }
            return payload
        }
    }

    /// The folder that holds manifest.json: the unpacked folder itself, or its single subfolder
    /// (zips made by hand often wrap everything in one folder).
    public static func manifestRoot(in folder: URL, fileManager: FileManager = .default) -> URL? {
        if fileManager.fileExists(atPath: folder.appendingPathComponent("manifest.json").path) { return folder }
        let children = (try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey],
                                                             options: [.skipsHiddenFiles])) ?? []
        let folders = children.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .filter { $0.lastPathComponent != "__MACOSX" }
        if folders.count == 1, fileManager.fileExists(atPath: folders[0].appendingPathComponent("manifest.json").path) {
            return folders[0]
        }
        return nil
    }
}

/// What Tabmap remembers about one installed extension.
public struct InstalledExtension: Codable, Identifiable, Equatable {
    public enum Kind: String, Codable, Equatable {
        /// A folder the user picked; loaded where it is, so edits show up on reload (like "Load unpacked").
        case folder
        /// A .crx, .xpi or .zip (from a file or a store), unpacked into Tabmap's own folder.
        case package
        /// A Safari web extension inside an app on this Mac (an .appex).
        case safari
    }

    /// Also the WebKit context's unique identifier, so the extension keeps its storage across launches.
    public let id: String
    public var kind: Kind
    /// The folder or .appex WebKit loads from.
    public var path: String
    public var name: String
    public var version: String
    public var enabled: Bool
    /// Shown as its own button in the address island rather than only in the extensions menu.
    public var pinned: Bool
    /// Where it came from, for display and updating: a store, a file path, a bundle identifier.
    public var store: ExtensionStoreLink.Store?
    public var storeID: String?
    public var origin: String?
    public var addedAt: Date

    public init(id: String = UUID().uuidString, kind: Kind, path: String, name: String, version: String,
                enabled: Bool = true, pinned: Bool = false, store: ExtensionStoreLink.Store? = nil,
                storeID: String? = nil, origin: String? = nil, addedAt: Date = Date()) {
        self.id = id
        self.kind = kind
        self.path = path
        self.name = name
        self.version = version
        self.enabled = enabled
        self.pinned = pinned
        self.store = store
        self.storeID = storeID
        self.origin = origin
        self.addedAt = addedAt
    }

    public var storeLink: ExtensionStoreLink? {
        guard let store, let storeID else { return nil }
        return ExtensionStoreLink(store: store, id: storeID)
    }
}

/// Reads a manifest before WebKit does, to warn about things WebKit's extension support doesn't do.
public enum ManifestCheck {
    /// Plain-language notes about parts of the manifest that won't work in Tabmap.
    public static func limitations(of manifest: [String: Any]) -> [String] {
        var notes: [String] = []
        let permissions = Set(((manifest["permissions"] as? [Any]) ?? []).compactMap { $0 as? String })
            .union(((manifest["optional_permissions"] as? [Any]) ?? []).compactMap { $0 as? String })
        let unsupported: [(String, String)] = [
            ("webRequestBlocking", "blocking web requests (it can watch requests but not block or change them)"),
            ("nativeMessaging", "talking to a companion app on this Mac"),
            ("debugger", "the debugger API"),
            ("identity", "signing in through the browser (chrome.identity)"),
            ("offscreen", "offscreen documents"),
            ("sidePanel", "a side panel"),
            ("tabGroups", "tab groups"),
            ("proxy", "proxy settings"),
            ("downloads", "the downloads API"),
            ("history", "the history API"),
            ("bookmarks", "the bookmarks API"),
            ("contentSettings", "content settings"),
            ("privacy", "privacy settings"),
            ("management", "managing other extensions"),
            ("pageCapture", "saving pages"),
            ("tabCapture", "capturing tab audio or video"),
            ("desktopCapture", "screen capture"),
            ("ttsEngine", "being a speech engine"),
            ("notifications", "system notifications"),
        ]
        for (permission, what) in unsupported where permissions.contains(permission) {
            notes.append("Uses \(what), which WebKit doesn't offer, so that part won't work.")
        }
        if manifest["side_panel"] != nil || manifest["sidebar_action"] != nil {
            if !notes.contains(where: { $0.contains("side panel") }) {
                notes.append("Has a sidebar or side panel, which Tabmap doesn't show.")
            }
        }
        if manifest["chrome_url_overrides"] != nil {
            notes.append("Replaces browser pages (new tab, history), which Tabmap only partly supports.")
        }
        if manifest["devtools_page"] != nil {
            notes.append("Adds to the developer tools, which Tabmap doesn't support.")
        }
        return notes
    }
}
