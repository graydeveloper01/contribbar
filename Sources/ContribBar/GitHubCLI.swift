import Foundation
import Synchronization

/// The GitHub CLI (`gh`) as the Work section's way in: where it's installed, its token, and whose token it is.
/// The token is kept in memory and only re-read after a 401 or an explicit re-check.
enum GitHubCLI {
    struct Account: Sendable, Equatable, CustomStringConvertible {
        let path: String
        let token: String
        let login: String
        /// From `X-OAuth-Scopes`; nil when GitHub doesn't send the header (fine-grained tokens).
        let scopes: Set<String>?

        /// Classic tokens need `repo` for private repos; fine-grained ones carry their own repo grants.
        var canReadPrivateRepos: Bool { scopes?.contains("repo") ?? true }

        // Keeps the token out of logs and debugger output.
        var description: String { "GitHubCLI.Account(login: \(login), path: \(path), scopes: \(scopes.map { $0.sorted() } ?? []))" }
    }

    enum Status: Sendable, Equatable {
        case notInstalled
        case signedOut(path: String)
        case signedIn(Account)
    }

    enum LookupError: LocalizedError {
        case http(Int)

        var errorDescription: String? {
            switch self {
            case .http(let code): "GitHub returned HTTP \(code) while checking your GitHub CLI login."
            }
        }
    }

    /// GUI apps don't inherit the shell PATH, so look in the usual install locations first.
    static let candidatePaths = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"]

    private struct Cache {
        var path: String?
        var shellLookupDone = false
        var account: Account?
    }

    private static let cache = Mutex(Cache())

    // MARK: Locating gh

    /// Blocking (may spawn a login shell once) — call off the main thread.
    static func executablePath() -> String? {
        let fm = FileManager.default
        if let path = cache.withLock({ $0.path }), fm.isExecutableFile(atPath: path) { return path }
        if let path = candidatePaths.first(where: fm.isExecutableFile(atPath:)) {
            cache.withLock { $0.path = path }
            return path
        }
        // Installed somewhere else (MacPorts, Nix, ~/bin…): ask the login shell, but only once per check.
        guard !cache.withLock({ $0.shellLookupDone }) else { return nil }
        let found = shellLookup().flatMap { fm.isExecutableFile(atPath: $0) ? $0 : nil }
        cache.withLock {
            $0.shellLookupDone = true
            $0.path = found
        }
        return found
    }

    private static func shellLookup() -> String? {
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        guard let output = run(shell, ["-lc", "command -v gh"], timeout: 5) else { return nil }
        // Login scripts may print banners; the path is the last line.
        return output.split(whereSeparator: \.isNewline).last.map(String.init)
    }

    // MARK: Token

    /// Runs `gh auth token`. Blocking — call off the main thread.
    static func readToken(path: String) -> String? {
        guard let token = run(path, ["auth", "token"], timeout: 10), !token.isEmpty else { return nil }
        return token
    }

    /// Forget the cached token and account (after a 401), so the next `status()` runs gh again.
    static func dropCachedToken() {
        cache.withLock { $0.account = nil }
    }

    /// "Check again": also forget where gh was (or wasn't) found, in case it was just installed or moved.
    static func resetLookup() {
        cache.withLock { $0 = Cache() }
    }

    // MARK: Status

    /// The cached account when there is one; otherwise locates gh, reads its token and asks GitHub whose it is.
    /// Throws only when GitHub can't be reached (or errors), so a network blip isn't mistaken for "signed out".
    static func status(session: URLSession = .shared) async throws -> Status {
        if let account = cache.withLock({ $0.account }) { return .signedIn(account) }

        let local = await Task.detached(priority: .userInitiated) { () -> (path: String, token: String?)? in
            guard let path = executablePath() else { return nil }
            return (path, readToken(path: path))
        }.value
        guard let local else { return .notInstalled }
        guard let token = local.token else { return .signedOut(path: local.path) }

        guard let (login, scopes) = try await whoAmI(token: token, session: session) else {
            return .signedOut(path: local.path)  // gh still holds a token GitHub no longer accepts
        }
        let account = Account(path: local.path, token: token, login: login, scopes: scopes)
        cache.withLock { $0.account = account }
        return .signedIn(account)
    }

    /// `GET /user` → login plus classic scopes. nil means the token was rejected (401).
    private static func whoAmI(token: String, session: URLSession) async throws -> (String, Set<String>?)? {
        var request = URLRequest(url: URL(string: "https://api.github.com/user")!)
        request.setValue("bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("ContribBar", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        let (data, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        if status == 401 { return nil }
        guard (200..<300).contains(status) else { throw LookupError.http(status) }
        struct User: Decodable { let login: String }
        let login = try JSONDecoder().decode(User.self, from: data).login
        return (login, parseScopes(http?.value(forHTTPHeaderField: "X-OAuth-Scopes")))
    }

    /// "gist, read:org, repo" → ["gist", "read:org", "repo"]; a missing header stays nil.
    static func parseScopes(_ header: String?) -> Set<String>? {
        guard let header else { return nil }
        return Set(header.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }

    // MARK: Process

    /// Runs a command and returns trimmed stdout, or nil on failure, non-zero exit or timeout. Blocking.
    private static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return nil }
        // Drain stdout concurrently: a full pipe would stall the child, and a hung child must not block us past the timeout.
        let data = Mutex(Data())
        let drained = DispatchSemaphore(value: 0)
        let reader = output.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async {
            let bytes = reader.readDataToEndOfFile()
            data.withLock { $0 = bytes }
            drained.signal()
        }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            return nil
        }
        _ = drained.wait(timeout: .now() + 1)  // a grandchild could keep the pipe open; don't wait on it for long
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data.withLock { $0 }, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
