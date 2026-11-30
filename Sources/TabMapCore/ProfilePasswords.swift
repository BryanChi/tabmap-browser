import Foundation

/// Which saved logins belong to which profile. Logins live in the login keychain as internet
/// passwords. The default profile owns the untagged items (everything saved before profiles, and
/// what Safari, Chrome or Keychain Access put there); every other profile tags its items with
/// `kSecAttrSecurityDomain = "tabmap-profile-<uuid>"` and sees only those.
public enum ProfilePasswords {
    public static let tagPrefix = "tabmap-profile-"

    /// The security-domain tag for `profile`'s logins, or nil for the default profile (untagged).
    public static func tag(for profile: Profile) -> String? {
        profile.isDefault ? nil : tagPrefix + profile.id.uuidString.lowercased()
    }

    /// Whether a keychain item with this security domain belongs to `profile`.
    public static func belongs(securityDomain: String?, to profile: Profile) -> Bool {
        if let tag = tag(for: profile) { return securityDomain?.lowercased() == tag }
        guard let domain = securityDomain?.lowercased() else { return true }
        return !domain.hasPrefix(tagPrefix)
    }
}
