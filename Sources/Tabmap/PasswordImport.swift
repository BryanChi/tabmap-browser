import Foundation
import Security
import TabMapCore

/// Saves imported logins to the login keychain as internet passwords, the same items the password autofill reads:
/// server = host, account = username, protocol https or http, label = host, comment = note, not synchronised.
/// A login already there for the same site and username has its password updated when it differs.
/// Logins go to the profile doing the import (see `ProfileKeychain`), so Work's imports stay out of Personal.
enum PasswordImport {
    struct Result {
        var added = 0
        var updated = 0
        var unchanged = 0
        var failed = 0
    }

    static func save(_ logins: [ImportedLogin]) -> Result {
        var result = Result()
        var seen = Set<String>()
        for login in logins {
            let host = login.host
            guard !host.isEmpty, seen.insert(host + "\u{0}" + login.username).inserted else { continue }
            switch save(login, host: host) {
            case .added: result.added += 1
            case .updated: result.updated += 1
            case .unchanged: result.unchanged += 1
            case .failed: result.failed += 1
            }
        }
        return result
    }

    private enum Outcome { case added, updated, unchanged, failed }

    private static func save(_ login: ImportedLogin, host: String) -> Outcome {
        let secret = Data(login.password.utf8)
        // Only this profile's item counts as "already there"; another profile's login stays untouched.
        if let item = ProfileKeychain.items([kSecAttrServer as String: host,
                                             kSecAttrAccount as String: login.username]).first {
            if (try? ProfileKeychain.data(of: item)) == secret { return .unchanged }
            return ProfileKeychain.update(item, data: secret) == errSecSuccess ? .updated : .failed
        }
        let secure = login.url.scheme?.lowercased() != "http"
        return ProfileKeychain.add(host: host, account: login.username, data: secret, secure: secure,
                                   note: login.note) == errSecSuccess ? .added : .failed
    }
}
