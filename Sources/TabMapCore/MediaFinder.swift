import Foundation

// Pure rules for "Save Video or Audio": what a page reported about its media, how each one is
// delivered, which of them can be saved, and how HLS playlists are read. The app side
// (Sources/Tabmap/MediaSaver.swift) gathers the reports and does the saving.

public enum MediaKind: String, Codable, Equatable {
    case video, audio
}

/// How a piece of media reaches the player, which decides whether it can be saved.
public enum MediaDelivery: Equatable {
    /// One ordinary file (mp4, webm, mp3...), saved as it is. The string is the file extension.
    case file(String)
    /// An HLS playlist (.m3u8). Saved by fetching its pieces in order, when it is not protected.
    case hls
    /// A DASH manifest (.mpd). Picture and sound come as separate streams; not saved.
    case dash
    /// Fed to the player piece by piece from script (Media Source Extensions). There is no file.
    case blob
    /// Encrypted with DRM (FairPlay, Widevine and the like). Never saved.
    case protected
    /// A data: address, or anything else we can't fetch.
    case unknown
}

/// One <video> or <audio> element, as the page script saw it.
public struct MediaElementReport: Equatable {
    public var kind: MediaKind
    /// currentSrc first, then src, then each <source>; absolute addresses.
    public var sources: [String]
    public var types: [String]
    public var playing: Bool
    public var duration: Double?
    public var width: Int
    public var height: Int
    /// mediaKeys set or an "encrypted" event seen.
    public var encrypted: Bool
    public var poster: String?

    public init(kind: MediaKind, sources: [String], types: [String] = [], playing: Bool = false,
                duration: Double? = nil, width: Int = 0, height: Int = 0, encrypted: Bool = false,
                poster: String? = nil) {
        self.kind = kind
        self.sources = sources
        self.types = types
        self.playing = playing
        self.duration = duration
        self.width = width
        self.height = height
        self.encrypted = encrypted
        self.poster = poster
    }
}

/// A media-looking request the page made (from the page's resource timing).
public struct NetworkMediaReport: Equatable {
    public var url: String
    public var initiator: String
    public var size: Int

    public init(url: String, initiator: String = "", size: Int = 0) {
        self.url = url
        self.initiator = initiator
        self.size = size
    }
}

/// Everything one frame of a page reported.
public struct MediaFrameReport: Equatable {
    public var frameURL: String
    public var title: String
    public var elements: [MediaElementReport]
    public var network: [NetworkMediaReport]

    public init(frameURL: String, title: String = "", elements: [MediaElementReport] = [],
                network: [NetworkMediaReport] = []) {
        self.frameURL = frameURL
        self.title = title
        self.elements = elements
        self.network = network
    }

    /// Reads the dictionary the page script posts. Nil when it isn't one.
    public init?(body: Any) {
        guard let dict = body as? [String: Any] else { return nil }
        frameURL = dict["frame"] as? String ?? ""
        title = dict["title"] as? String ?? ""
        elements = (dict["elements"] as? [[String: Any]] ?? []).compactMap { e in
            guard let kindRaw = e["kind"] as? String, let kind = MediaKind(rawValue: kindRaw) else { return nil }
            func int(_ key: String) -> Int { (e[key] as? NSNumber)?.intValue ?? 0 }
            let duration = (e["duration"] as? NSNumber)?.doubleValue
            return MediaElementReport(
                kind: kind,
                sources: (e["sources"] as? [String] ?? []).filter { !$0.isEmpty },
                types: e["types"] as? [String] ?? [],
                playing: (e["playing"] as? Bool) ?? false,
                duration: duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil },
                width: int("width"), height: int("height"),
                encrypted: (e["encrypted"] as? Bool) ?? false,
                poster: (e["poster"] as? String).flatMap { $0.isEmpty ? nil : $0 })
        }
        network = (dict["network"] as? [[String: Any]] ?? []).compactMap { n in
            guard let url = n["url"] as? String, !url.isEmpty else { return nil }
            return NetworkMediaReport(url: url, initiator: n["initiator"] as? String ?? "",
                                      size: (n["size"] as? NSNumber)?.intValue ?? 0)
        }
    }
}

/// What we learned by reading an HLS playlist the page uses.
public struct HLSProbe: Equatable {
    public var isMaster: Bool
    /// Playlists a master playlist points at (its variants and renditions), so they can be hidden.
    public var children: [String]
    public var encrypted: Bool
    public var live: Bool
    /// Every variant keeps its sound in a separate playlist.
    public var separateAudio: Bool
    public var duration: Double?
    public var width: Int
    public var height: Int
    /// The playlist could not be read.
    public var failed: Bool

    public init(isMaster: Bool = false, children: [String] = [], encrypted: Bool = false, live: Bool = false,
                separateAudio: Bool = false, duration: Double? = nil, width: Int = 0, height: Int = 0,
                failed: Bool = false) {
        self.isMaster = isMaster
        self.children = children
        self.encrypted = encrypted
        self.live = live
        self.separateAudio = separateAudio
        self.duration = duration
        self.width = width
        self.height = height
        self.failed = failed
    }
}

/// One entry in the "media on this page" list.
public struct MediaItem: Identifiable, Equatable {
    public var id: String { address }
    /// The address the media comes from (may be blob: or data:).
    public var address: String
    public var kind: MediaKind
    public var delivery: MediaDelivery
    public var playing: Bool
    public var duration: Double?
    public var width: Int
    public var height: Int
    /// Only seen in the page's requests, not on an element.
    public var fromNetwork: Bool
    /// The frame it was found in, sent as the Referer when saving.
    public var frameURL: String
    public var size: Int
    /// Set for HLS once the playlist has been read: why it can't be saved, if it can't.
    public var probe: HLSProbe?

    public var url: URL? { URL(string: address) }

    /// True when the Save button works for this one.
    public var canSave: Bool {
        switch delivery {
        case .file: return true
        case .hls:
            guard let probe else { return true } // read when saving
            return !probe.encrypted && !probe.live && !probe.separateAudio && !probe.failed
        case .dash, .blob, .protected, .unknown: return false
        }
    }

    /// One short line on how it is delivered and, if it can't be saved, why.
    public var note: String {
        switch delivery {
        case .file(let ext): return ext.isEmpty ? "File" : "\(ext.uppercased()) file"
        case .hls:
            guard let probe else { return "HLS stream" }
            if probe.failed { return "HLS stream · couldn't be read" }
            if probe.encrypted { return "HLS stream · encrypted, can't be saved" }
            if probe.live { return "Live stream · can't be saved" }
            if probe.separateAudio { return "HLS stream · sound comes separately, can't be saved yet" }
            return "HLS stream · saved piece by piece"
        case .dash: return "DASH stream · can't be saved yet"
        case .blob: return "Streamed into the player in pieces · no file to save"
        case .protected: return "Protected (DRM) · can't be saved"
        case .unknown: return "Can't be saved"
        }
    }

    /// "1920×1080 · 3:24", or the parts of it that are known.
    public var details: String {
        var parts: [String] = []
        let w = width > 0 ? width : probe?.width ?? 0
        let h = height > 0 ? height : probe?.height ?? 0
        if kind == .video, w > 0, h > 0 { parts.append("\(w)×\(h)") }
        if let d = duration ?? probe?.duration { parts.append(MediaFinder.clock(d)) }
        if size > 0, delivery != .hls { parts.append(MediaFinder.bytes(size)) }
        return parts.joined(separator: " · ")
    }
}

public enum MediaFinder {
    static let videoExtensions: Set<String> = ["mp4", "m4v", "mov", "webm", "ogv", "mkv", "avi", "3gp"]
    static let audioExtensions: Set<String> = ["mp3", "m4a", "aac", "wav", "flac", "ogg", "oga", "opus", "weba"]
    /// Pieces of a stream: never listed on their own.
    static let segmentExtensions: Set<String> = ["ts", "m4s", "m4f", "cmfv", "cmfa", "fmp4", "m4v-seg"]

    static func pathExtension(_ address: String) -> String {
        guard let url = URL(string: address) else { return "" }
        return url.pathExtension.lowercased()
    }

    /// How the media at `address` is delivered, judged from the address and any declared type.
    public static func delivery(for address: String, type: String? = nil, encrypted: Bool = false) -> MediaDelivery {
        if encrypted { return .protected }
        let lower = address.lowercased()
        if lower.hasPrefix("blob:") || lower.hasPrefix("mediasource:") || lower.hasPrefix("mediastream:") { return .blob }
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return .unknown }
        let ext = pathExtension(address)
        let mime = (type ?? "").lowercased()
        if ext == "m3u8" || ext == "m3u" || mime.contains("mpegurl") { return .hls }
        if ext == "mpd" || mime.contains("dash+xml") { return .dash }
        if videoExtensions.contains(ext) || audioExtensions.contains(ext) { return .file(ext) }
        if let fromType = extensionFor(mime: mime) { return .file(fromType) }
        // An element plays it, so it is a file of some kind even without a telling name.
        return .file("")
    }

    static func extensionFor(mime: String) -> String? {
        let base = mime.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        switch base {
        case "video/mp4": return "mp4"
        case "video/webm": return "webm"
        case "video/quicktime": return "mov"
        case "video/ogg": return "ogv"
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/mp4", "audio/x-m4a", "audio/aac": return "m4a"
        case "audio/wav", "audio/x-wav", "audio/wave": return "wav"
        case "audio/ogg": return "ogg"
        case "audio/webm": return "weba"
        case "audio/flac": return "flac"
        default: return nil
        }
    }

    /// True for a piece of a larger stream, or a byte range of a file, which is not worth listing.
    public static func isSegment(_ address: String) -> Bool {
        let ext = pathExtension(address)
        if segmentExtensions.contains(ext) { return true }
        if let query = URL(string: address)?.query?.lowercased() {
            if query.contains("range=") || query.contains("bytestart=") || query.contains("byterange=") { return true }
        }
        // Common segment names: seg-12-v1.mp4, chunk_3.m4a, fragment 5, init.mp4.
        let name = (URL(string: address)?.lastPathComponent ?? "").lowercased()
        if ["init.", "init-", "init_"].contains(where: { name.hasPrefix($0) }) { return true }
        for marker in ["seg-", "seg_", "segment", "chunk-", "chunk_", "frag-", "frag_", "fragment"] where name.contains(marker) {
            return true
        }
        return false
    }

    static func kindFromAddress(_ address: String, fallback: MediaKind = .video) -> MediaKind {
        let ext = pathExtension(address)
        if audioExtensions.contains(ext) { return .audio }
        if videoExtensions.contains(ext) { return .video }
        return fallback
    }

    /// The list to show, best first: playing before paused, video before audio, bigger before smaller,
    /// saveable before not. Media an element plays and the same address seen in requests appear once.
    /// HLS playlists that a master playlist points at are hidden behind it.
    public static func items(from frames: [MediaFrameReport], probes: [String: HLSProbe] = [:]) -> [MediaItem] {
        var byAddress: [String: MediaItem] = [:]
        var order: [String] = []

        func add(_ item: MediaItem) {
            if var existing = byAddress[item.address] {
                existing.playing = existing.playing || item.playing
                if existing.fromNetwork && !item.fromNetwork {
                    existing.fromNetwork = false
                    existing.kind = item.kind
                }
                existing.duration = existing.duration ?? item.duration
                if existing.width == 0 { existing.width = item.width; existing.height = item.height }
                existing.size = max(existing.size, item.size)
                if item.delivery == .protected { existing.delivery = .protected }
                byAddress[item.address] = existing
            } else {
                byAddress[item.address] = item
                order.append(item.address)
            }
        }

        for frame in frames {
            for element in frame.elements {
                // The address actually playing; the rest are fallbacks the browser didn't choose.
                guard let address = element.sources.first else { continue }
                let type = element.types.first
                add(MediaItem(address: address, kind: element.kind,
                              delivery: delivery(for: address, type: type, encrypted: element.encrypted),
                              playing: element.playing, duration: element.duration,
                              width: element.width, height: element.height,
                              fromNetwork: false, frameURL: frame.frameURL, size: 0))
            }
            for request in frame.network {
                guard !isSegment(request.url) else { continue }
                let d = delivery(for: request.url)
                // Requests only count when they look like media by their address.
                switch d {
                case .hls, .dash: break
                case .file(let ext) where !ext.isEmpty: break
                default: continue
                }
                let fallback: MediaKind = request.initiator == "audio" ? .audio : .video
                add(MediaItem(address: request.url, kind: kindFromAddress(request.url, fallback: fallback),
                              delivery: d, playing: false, duration: nil, width: 0, height: 0,
                              fromNetwork: true, frameURL: frame.frameURL, size: request.size))
            }
        }

        // Variant playlists of a master playlist on the list are reached through the master.
        let hidden = Set(probes.values.filter(\.isMaster).flatMap(\.children))
        var items = order.compactMap { byAddress[$0] }.filter { !hidden.contains($0.address) }
        for index in items.indices where items[index].delivery == .hls {
            items[index].probe = probes[items[index].address]
        }
        // A protected element makes any stream from the same frame suspect: don't offer it.
        let protectedFrames = Set(items.filter { $0.delivery == .protected }.map(\.frameURL))
        for index in items.indices where protectedFrames.contains(items[index].frameURL) {
            if items[index].delivery == .hls || items[index].delivery == .dash { items[index].delivery = .protected }
        }

        return items.enumerated().sorted { a, b in
            let x = a.element, y = b.element
            if x.playing != y.playing { return x.playing }
            if x.canSave != y.canSave { return x.canSave }
            if x.kind != y.kind { return x.kind == .video }
            let ax = x.width * x.height, ay = y.width * y.height
            if ax != ay { return ax > ay }
            if x.fromNetwork != y.fromNetwork { return !x.fromNetwork }
            return a.offset < b.offset
        }.map(\.element)
    }

    // MARK: Names

    /// The name to save a file under. Keeps the server's name when it says something; otherwise
    /// names it after the page ("Interview with ….mp4"), keeping the server's extension.
    public static func filename(server: String, pageTitle: String, fallbackExtension: String = "") -> String {
        let serverName = (server as NSString).lastPathComponent
        let serverExt = (serverName as NSString).pathExtension.lowercased()
        let hasExt = !serverExt.isEmpty && serverExt.count <= 5 && serverExt.allSatisfy { $0.isLetter || $0.isNumber }
        let stem = hasExt ? (serverName as NSString).deletingPathExtension : serverName
        let ext = hasExt ? serverExt : fallbackExtension
        func named(_ base: String) -> String { ext.isEmpty ? base : "\(base).\(ext)" }
        if !isGeneric(stem) { return named(stem) }
        let title = cleanTitle(pageTitle)
        return named(title.isEmpty ? (stem.isEmpty ? "media" : stem) : title)
    }

    /// Names that say nothing: "video", "master", "index", "playlist", long hashes and ids.
    static func isGeneric(_ stem: String) -> Bool {
        let s = stem.lowercased()
        if s.isEmpty { return true }
        let words: Set<String> = ["video", "audio", "media", "master", "index", "playlist", "manifest", "stream",
                                  "main", "file", "download", "videoplayback", "source", "default", "hls", "output",
                                  "prog_index", "mp4", "high", "low", "medium", "hd", "sd"]
        if words.contains(s) { return true }
        let letters = s.filter(\.isLetter).count
        let digits = s.filter(\.isNumber).count
        // a1b2c3d4e5f6..., 1080p_4500k, 8237492837
        if s.count >= 16 && !s.contains(" ") && !s.contains("-") && !s.contains("_") { return true }
        if digits > 0 && letters <= 2 { return true }
        if s.count >= 24 && digits * 3 >= s.count { return true }
        return false
    }

    static func cleanTitle(_ title: String) -> String {
        var t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        // "Clip name - YouTube", "Episode 4 | Site": drop the site part.
        for separator in [" | ", " – ", " — ", " - "] {
            if let range = t.range(of: separator, options: .backwards), t.distance(from: t.startIndex, to: range.lowerBound) >= 8 {
                t = String(t[..<range.lowerBound])
                break
            }
        }
        t = t.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: " -")
        t = t.components(separatedBy: .controlCharacters).joined()
        if t.count > 80 { t = String(t.prefix(80)).trimmingCharacters(in: .whitespaces) }
        return t
    }

    // MARK: Formatting

    public static func clock(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    public static func bytes(_ count: Int) -> String {
        let mb = Double(count) / 1_000_000
        if mb >= 1000 { return String(format: "%.1f GB", mb / 1000) }
        if mb >= 1 { return String(format: "%.0f MB", mb) }
        return String(format: "%.0f KB", max(1, Double(count) / 1000))
    }
}

// MARK: HLS playlists

/// An HLS playlist, read far enough to save an ordinary on-demand stream.
public enum HLSPlaylist: Equatable {
    /// Variants, and the separate sound or subtitle playlists they refer to.
    case master([Variant], renditions: [URL])
    case media(Media)

    public struct Variant: Equatable {
        public var url: URL
        public var bandwidth: Int
        public var width: Int
        public var height: Int
        /// The AUDIO group, when the variant names one.
        public var audioGroup: String?
        /// True when that group's sound lives in its own playlist (not inside this variant's pieces).
        public var separateAudio: Bool
    }

    public struct Segment: Equatable {
        public var url: URL
        public var duration: Double
        /// EXT-X-BYTERANGE: (offset, length).
        public var range: (Int, Int)?

        public static func == (a: Segment, b: Segment) -> Bool {
            a.url == b.url && a.duration == b.duration && a.range?.0 == b.range?.0 && a.range?.1 == b.range?.1
        }
    }

    public struct Media: Equatable {
        public var segments: [Segment]
        /// EXT-X-MAP: the fMP4 header that goes before the pieces.
        public var initSegment: Segment?
        /// Any EXT-X-KEY other than METHOD=NONE.
        public var encrypted: Bool
        /// No EXT-X-ENDLIST: still being written (live).
        public var live: Bool

        public var duration: Double { segments.reduce(0) { $0 + $1.duration } }

        /// "mp4" for fMP4 streams (play in QuickTime), "ts" for MPEG-TS ones, "aac"/"mp3" for audio-only.
        public var fileExtension: String {
            if initSegment != nil { return "mp4" }
            let ext = segments.first?.url.pathExtension.lowercased() ?? ""
            switch ext {
            case "m4s", "mp4", "m4v", "cmfv", "fmp4": return "mp4"
            case "m4a", "cmfa": return "m4a"
            case "aac": return "aac"
            case "mp3": return "mp3"
            default: return "ts"
            }
        }
    }

    /// Reads a playlist. `base` is the playlist's own address, for relative entries.
    public static func parse(_ text: String, base: URL) -> HLSPlaylist? {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.first?.hasPrefix("#EXTM3U") == true else { return nil }

        if lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF") }) {
            // Audio groups whose renditions have their own URI.
            var separateGroups: Set<String> = []
            var renditions: [URL] = []
            for line in lines where line.hasPrefix("#EXT-X-MEDIA:") {
                let attrs = attributes(line)
                if let uri = attrs["URI"], let url = URL(string: uri, relativeTo: base)?.absoluteURL { renditions.append(url) }
                if attrs["TYPE"] == "AUDIO", attrs["URI"] != nil, let group = attrs["GROUP-ID"] { separateGroups.insert(group) }
            }
            var variants: [Variant] = []
            var pending: [String: String]?
            for line in lines {
                if line.hasPrefix("#EXT-X-STREAM-INF:") {
                    pending = attributes(line)
                } else if !line.hasPrefix("#"), let attrs = pending {
                    pending = nil
                    guard let url = URL(string: line, relativeTo: base)?.absoluteURL else { continue }
                    let size = (attrs["RESOLUTION"] ?? "").lowercased().split(separator: "x").compactMap { Int($0) }
                    let group = attrs["AUDIO"]
                    variants.append(Variant(url: url,
                                            bandwidth: Int(attrs["BANDWIDTH"] ?? "") ?? 0,
                                            width: size.count == 2 ? size[0] : 0,
                                            height: size.count == 2 ? size[1] : 0,
                                            audioGroup: group,
                                            separateAudio: group.map { separateGroups.contains($0) } ?? false))
                }
            }
            return .master(variants, renditions: renditions)
        }

        var segments: [Segment] = []
        var initSegment: Segment?
        var encrypted = false
        var ended = false
        var duration: Double = 0
        var nextRange: (Int, Int)?
        var lastEnd: [URL: Int] = [:]
        for line in lines {
            if line.hasPrefix("#EXTINF:") {
                let value = line.dropFirst("#EXTINF:".count).split(separator: ",").first ?? ""
                duration = Double(value.trimmingCharacters(in: .whitespaces)) ?? 0
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                nextRange = byteRange(String(line.dropFirst("#EXT-X-BYTERANGE:".count)))
            } else if line.hasPrefix("#EXT-X-KEY:") || line.hasPrefix("#EXT-X-SESSION-KEY:") {
                let method = (attributes(line)["METHOD"] ?? "NONE").uppercased()
                if method != "NONE" { encrypted = true }
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let attrs = attributes(line)
                if let uri = attrs["URI"], let url = URL(string: uri, relativeTo: base)?.absoluteURL {
                    initSegment = Segment(url: url, duration: 0, range: attrs["BYTERANGE"].flatMap { byteRange($0) })
                }
            } else if line.hasPrefix("#EXT-X-ENDLIST") {
                ended = true
            } else if !line.hasPrefix("#") {
                guard let url = URL(string: line, relativeTo: base)?.absoluteURL else { continue }
                var range = nextRange
                // A byte range without an offset continues where the last one of the same file ended.
                if let r = range, r.0 < 0 { range = (lastEnd[url] ?? 0, r.1) }
                if let r = range { lastEnd[url] = r.0 + r.1 }
                segments.append(Segment(url: url, duration: duration, range: range))
                duration = 0
                nextRange = nil
            }
        }
        return .media(Media(segments: segments, initSegment: initSegment, encrypted: encrypted, live: !ended))
    }

    /// The best variant whose sound is inside its own pieces, or nil when every one keeps it apart.
    public static func bestMuxedVariant(_ variants: [Variant]) -> Variant? {
        variants.filter { !$0.separateAudio }.max { a, b in
            a.bandwidth != b.bandwidth ? a.bandwidth < b.bandwidth : a.width * a.height < b.width * b.height
        }
    }

    /// "length@offset" → (offset, length); offset -1 when left out.
    static func byteRange(_ text: String) -> (Int, Int)? {
        let parts = text.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")).split(separator: "@")
        guard let length = Int(parts.first ?? "") else { return nil }
        let offset = parts.count > 1 ? Int(parts[1]) ?? -1 : -1
        return (offset, length)
    }

    /// KEY=VALUE,KEY="quoted, value" after the first colon.
    static func attributes(_ line: String) -> [String: String] {
        guard let colon = line.firstIndex(of: ":") else { return [:] }
        var result: [String: String] = [:]
        var key = "", value = "", inKey = true, quoted = false
        func flush() {
            let k = key.trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { result[k.uppercased()] = value }
            key = ""; value = ""; inKey = true
        }
        for ch in line[line.index(after: colon)...] {
            if inKey {
                if ch == "=" { inKey = false } else if ch == "," { flush() } else { key.append(ch) }
            } else if ch == "\"" {
                quoted.toggle()
            } else if ch == "," && !quoted {
                flush()
            } else {
                value.append(ch)
            }
        }
        flush()
        return result
    }

    /// What the media list shows for a playlist before saving.
    public func probe(base: URL) -> HLSProbe {
        switch self {
        case .master(let variants, let renditions):
            let best = HLSPlaylist.bestMuxedVariant(variants)
            let biggest = variants.max { $0.width * $0.height < $1.width * $1.height }
            return HLSProbe(isMaster: true,
                            children: (variants.map(\.url) + renditions).map(\.absoluteString),
                            separateAudio: !variants.isEmpty && best == nil,
                            width: (best ?? biggest)?.width ?? 0,
                            height: (best ?? biggest)?.height ?? 0,
                            failed: variants.isEmpty)
        case .media(let media):
            return HLSProbe(encrypted: media.encrypted, live: media.live,
                            duration: media.duration > 0 ? media.duration : nil,
                            failed: media.segments.isEmpty)
        }
    }
}
