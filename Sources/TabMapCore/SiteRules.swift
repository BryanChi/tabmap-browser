import Foundation

// Goes in Sources/TabMapCore. Pure rules behind per-site permissions and per-site zoom.

/// Something a web page has to ask before it can use.
public enum SitePermission: String, CaseIterable, Codable, Sendable {
    case camera, microphone, location, notifications

    public var title: String {
        switch self {
        case .camera: return "Camera"
        case .microphone: return "Microphone"
        case .location: return "Location"
        case .notifications: return "Notifications"
        }
    }

    public var symbol: String {
        switch self {
        case .camera: return "video"
        case .microphone: return "mic"
        case .location: return "location"
        case .notifications: return "bell"
        }
    }
}

/// What a site gets when it asks. `.ask` is the default and is never stored.
public enum SitePermissionDecision: String, CaseIterable, Codable, Sendable {
    case ask, allow, block

    public var title: String {
        switch self {
        case .ask: return "Ask"
        case .allow: return "Allow"
        case .block: return "Block"
        }
    }
}

public enum SiteRules {
    /// The key a site's settings are remembered under: the host, lowercased, without "www."
    /// and without a trailing dot. Ports are ignored. `nil` for pages that are not on a site
    /// (file:, about:, data:).
    public static func siteKey(for url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return nil }
        return siteKey(host: url.host)
    }

    public static func siteKey(host: String?) -> String? {
        guard var host = host?.lowercased(), !host.isEmpty else { return nil }
        while host.hasSuffix(".") { host.removeLast() }
        if host.hasPrefix("www."), host.count > 4 { host.removeFirst(4) }
        return host.isEmpty ? nil : host
    }

    /// Several kinds asked together (camera and microphone in one call) resolve together:
    /// any block wins, all allowed passes, anything else needs the person.
    public static func combined(_ decisions: [SitePermissionDecision]) -> SitePermissionDecision {
        if decisions.contains(.block) { return .block }
        if !decisions.isEmpty, decisions.allSatisfy({ $0 == .allow }) { return .allow }
        return .ask
    }

    // MARK: Zoom

    /// The zoom levels ⌘+ and ⌘- step through, the same ladder Safari uses.
    public static let zoomSteps: [Double] = [0.5, 0.67, 0.75, 0.8, 0.85, 0.9, 1.0, 1.1, 1.15, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

    /// The next level up (`direction` > 0) or down from `current`. A level that is not on the
    /// ladder (set by an older build or by hand) moves to the nearest step in that direction.
    public static func nextZoom(from current: Double, direction: Int) -> Double {
        let epsilon = 0.001
        if direction > 0 {
            return zoomSteps.first { $0 > current + epsilon } ?? zoomSteps.last!
        } else if direction < 0 {
            return zoomSteps.last { $0 < current - epsilon } ?? zoomSteps.first!
        }
        return current
    }

    public static func clampZoom(_ value: Double) -> Double {
        min(max(value, zoomSteps.first!), zoomSteps.last!)
    }

    /// "125%"
    public static func zoomLabel(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }
}
