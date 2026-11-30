import AppKit
import SwiftUI

/// Fetches and remembers one icon per site.
@MainActor
final class FaviconStore: ObservableObject {
    @Published private(set) var icons: [String: NSImage] = [:]
    private var requested: Set<String> = []

    func icon(for url: URL?) -> NSImage? {
        guard let url, let host = url.host, !host.isEmpty else { return nil }
        if let icon = icons[host] { return icon }
        if !requested.contains(host) {
            requested.insert(host)
            fetch(host: host, scheme: url.scheme ?? "https")
        }
        return nil
    }

    private func fetch(host: String, scheme: String) {
        guard scheme == "http" || scheme == "https",
              let iconURL = URL(string: "\(scheme)://\(host)/favicon.ico")
        else { return }
        Task { @MainActor [weak self] in
            if let image = await Self.image(at: iconURL) {
                self?.icons[host] = image
                return
            }
            // No /favicon.ico (chatgpt.com, gemini.google.com): use the icon the home page links to.
            guard let home = URL(string: "\(scheme)://\(host)/"),
                  let linked = await Self.linkedIcon(on: home),
                  let image = await Self.image(at: linked) else { return }
            self?.icons[host] = image
        }
    }

    private static func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.httpShouldHandleCookies = !PrivateWindow.isPrivate
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(WebTab.safariVersion) Safari/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        return request
    }

    private static func image(at url: URL) async -> NSImage? {
        guard let (data, response) = try? await URLSession.shared.data(for: request(url)),
              (response as? HTTPURLResponse)?.statusCode ?? 200 < 400,
              let image = NSImage(data: data), image.size.width > 0 else { return nil }
        return image
    }

    /// The best `<link rel="…icon…">` on a page: a PNG apple-touch-icon or icon over an SVG.
    private static func linkedIcon(on page: URL) async -> URL? {
        guard let (data, response) = try? await URLSession.shared.data(for: request(page)),
              let html = String(data: data.prefix(400_000), encoding: .utf8) else { return nil }
        let base = response.url ?? page
        var found: [(rank: Int, url: URL)] = []
        for tag in html.components(separatedBy: "<link").dropFirst().map({ String($0.prefix { $0 != ">" }) }) {
            let lower = tag.lowercased()
            guard lower.contains("icon"), let href = value(of: "href", in: tag),
                  let url = URL(string: href.replacingOccurrences(of: "&amp;", with: "&"), relativeTo: base)?.absoluteURL
            else { continue }
            let svg = url.pathExtension.lowercased() == "svg" || lower.contains("svg")
            let rank = (lower.contains("apple-touch-icon") ? 0 : 1) + (svg ? 2 : 0)
            found.append((rank, url))
        }
        return found.min { $0.rank < $1.rank }?.url
    }

    private static func value(of name: String, in tag: String) -> String? {
        for quote in ["\"", "'"] {
            guard let r = tag.lowercased().range(of: " \(name)=\(quote)") else { continue }
            guard let end = tag[r.upperBound...].firstIndex(of: Character(quote)) else { continue }
            return String(tag[r.upperBound..<end])
        }
        return nil
    }
}

struct FaviconView: View {
    @EnvironmentObject private var favicons: FaviconStore
    let url: URL?
    var size: CGFloat = 14

    var body: some View {
        Group {
            if let icon = favicons.icon(for: url) {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
            } else {
                // Monogram until (or instead of) a real icon.
                ZStack {
                    RoundedRectangle(cornerRadius: size * 0.25)
                        .fill(Color.secondary.opacity(0.25))
                    Text(monogram)
                        .font(.system(size: size * 0.65, weight: .semibold, design: .rounded))
                        .foregroundColor(.secondary)
                }
            }
        }
        .frame(width: size, height: size)
    }

    private var monogram: String {
        guard var host = url?.host else { return "•" }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host.first.map { String($0).uppercased() } ?? "•"
    }
}
