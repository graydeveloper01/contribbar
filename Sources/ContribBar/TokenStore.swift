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

    /// May run `gh` (on its own queue, shared with the Work section's lookup).
    static func resolve() async -> ResolvedToken? {
        if let token = saved() { return ResolvedToken(token: token, source: .keychain) }
        if let token = await ghCLIToken() { return ResolvedToken(token: token, source: .ghCLI) }
        return nil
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

    /// Same lookup as the Work section (usual install locations, then the login shell; github.com's token only).
    static func ghCLIToken() async -> String? {
        guard case .installed(_, .token(let token)) = await GitHubCLI.readLocal() else { return nil }
        return token
    }
}
