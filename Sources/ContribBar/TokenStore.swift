import Foundation
import Security

enum TokenSource: Sendable {
    case keychain
    case ghCLI
}

struct ResolvedToken: Sendable {
    let token: String
    let source: TokenSource
}

/// A token saved in the Keychain wins; otherwise fall back to the GitHub CLI's login.
enum TokenStore {
    private static let service = "local.contribbar"
    private static let account = "github-token"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    enum Resolution: Sendable {
        case token(ResolvedToken)
        case none
        /// gh didn't answer in time (a Keychain prompt left open, say), or wasn't asked again after it didn't:
        /// whether there's a token is unknown, which isn't the same as none.
        case ghTimedOut
    }

    /// May run `gh` (on its own queue, shared with the Work section's lookup) unless `askGH` is false, which
    /// counts as gh not answering. A token saved in the Keychain never needs gh.
    static func resolve(askGH: Bool = true) async -> Resolution {
        if let token = saved() { return .token(ResolvedToken(token: token, source: .keychain)) }
        guard askGH else { return .ghTimedOut }
        return switch await GitHubCLI.readLocal() {
        case .installed(_, .token(let token)): .token(ResolvedToken(token: token, source: .ghCLI))
        case .installed(_, .timedOut): .ghTimedOut
        case .installed(_, .none), .notInstalled: .none
        }
    }

    static func saved() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ token: String) throws {
        clear()
        var query = baseQuery
        query[kSecValueData as String] = Data(token.utf8)
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    static func clear() {
        SecItemDelete(baseQuery as CFDictionary)
    }
}
