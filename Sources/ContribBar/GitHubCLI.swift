import Darwin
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
        /// gh didn't answer in time (say, waiting on a Keychain prompt after an upgrade): unknown, not signed out.
        case timedOut(path: String)
        case signedIn(Account)
    }

    /// What one `gh auth token` run found.
    enum TokenRead: Sendable, Equatable, CustomStringConvertible {
        case token(String)
        case none
        case timedOut

        var description: String {
            switch self {
            case .token: "token(…)"  // never the token itself
            case .none: "none"
            case .timedOut: "timedOut"
            }
        }
    }

    /// gh's location and token, before GitHub is asked whose token it is.
    enum Local: Sendable, Equatable {
        case notInstalled
        case installed(path: String, TokenRead)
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
        /// A token read from gh that GitHub couldn't be asked about yet (offline): retries skip running gh again.
        var unverified: (path: String, token: String)?
        /// The lookup in progress, which anyone asking meanwhile shares.
        var inFlight: Task<Local, Never>?
    }

    private static let cache = Mutex(Cache())

    /// gh and the login shell block while they run, so they get their own serial queue rather than a thread
    /// of Swift's cooperative pool. Serial also means at most one of them runs at a time.
    private static let processQueue = DispatchQueue(label: "local.contribbar.gh", qos: .userInitiated)

    // MARK: Locating gh and reading its token

    /// Finds gh and runs `gh auth token`. Contributions and Work both ask at launch; while one lookup is
    /// running, every caller gets its result instead of starting another gh.
    static func readLocal() async -> Local {
        let task = cache.withLock { cache in
            if let running = cache.inFlight { return running }
            let task = Task.detached(priority: .userInitiated) { await onProcessQueue { lookUpLocal() } }
            cache.inFlight = task
            return task
        }
        let local = await task.value
        cache.withLock { if $0.inFlight == task { $0.inFlight = nil } }
        return local
    }

    private static func lookUpLocal() -> Local {
        guard let path = executablePath() else { return .notInstalled }
        return .installed(path: path, readToken(path: path))
    }

    /// Blocking (may spawn a login shell once); runs on `processQueue`.
    private static func executablePath() -> String? {
        let fm = FileManager.default
        if let path = cache.withLock({ $0.path }), fm.isExecutableFile(atPath: path) { return path }
        if let path = candidatePaths.first(where: fm.isExecutableFile(atPath:)) {
            cache.withLock { $0.path = path }
            return path
        }
        // Installed somewhere else (MacPorts, Nix, ~/bin…): ask the login shell, but only until "Check again".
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
        guard case .output(let output) = run(shell, ["-lc", "command -v gh"], timeout: 5) else { return nil }
        // Login scripts may print banners; the path is the last line.
        return output.split(whereSeparator: \.isNewline).last.map(String.init)
    }

    /// `gh auth token` for github.com only: without `--hostname`, gh answers for its default host, which can
    /// be a GitHub Enterprise server whose token must never be sent to api.github.com. Blocking.
    private static func readToken(path: String) -> TokenRead {
        switch run(path, tokenArguments, timeout: tokenTimeout) {
        case .output(let token) where !token.isEmpty: .token(token)
        case .timedOut: .timedOut
        case .output, .failed: .none
        }
    }

    static let tokenArguments = ["auth", "token", "--hostname", "github.com"]
    /// After a gh upgrade, macOS asks whether gh may read its Keychain item, and gh waits on the answer: give
    /// people time to read the prompt. A gh that really hangs is still killed (with everything it started).
    static let tokenTimeout: TimeInterval = 60

    /// Forget the cached token and account (after a 401, or to see whether gh's account changed),
    /// so the next `status()` runs gh again.
    static func dropCachedToken() {
        cache.withLock {
            $0.account = nil
            $0.unverified = nil
        }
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
        if let (path, token) = cache.withLock({ $0.unverified }) { return try await verify(token: token, path: path, session: session) }

        switch await readLocal() {
        case .notInstalled:
            return .notInstalled
        case .installed(let path, .none):
            return .signedOut(path: path)
        case .installed(let path, .timedOut):
            return .timedOut(path: path)
        case .installed(let path, .token(let token)):
            cache.withLock { $0.unverified = (path, token) }
            return try await verify(token: token, path: path, session: session)
        }
    }

    /// Asks GitHub whose token it is. If GitHub can't be reached, the token stays unverified for the next try.
    private static func verify(token: String, path: String, session: URLSession) async throws -> Status {
        let whoAmI = try await whoAmI(token: token, session: session)
        cache.withLock { $0.unverified = nil }
        guard let (login, scopes) = whoAmI else {
            return .signedOut(path: path)  // gh still holds a token GitHub no longer accepts
        }
        let account = Account(path: path, token: token, login: login, scopes: scopes)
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

    enum RunResult: Equatable {
        /// Exited 0; trimmed stdout.
        case output(String)
        /// Couldn't start, or exited non-zero.
        case failed
        case timedOut
    }

    private static func onProcessQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            processQueue.async { continuation.resume(returning: work()) }
        }
    }

    /// Runs a command with stdin and stderr on /dev/null and returns its stdout. The child gets its own process
    /// group, and on timeout the whole group is killed, so nothing it started (a login script, a credential
    /// helper) lives on or holds the pipe open. Nothing here blocks past `timeout`. Blocking.
    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) -> RunResult {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { return .failed }
        let (readEnd, writeEnd) = (fds[0], fds[1])
        defer { close(readEnd) }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, STDOUT_FILENO)
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // A new process group (pgid = its pid), only the three descriptors above, default signal handling.
        var noSignals = sigset_t(), allSignals = sigset_t()
        sigemptyset(&noSignals)
        sigfillset(&allSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setpgroup(&attributes, 0)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
                                                    | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))

        let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, executable, &actions, &attributes, argv, environ)
        close(writeEnd)  // only the child writes now, so EOF means it (and anything it started) closed stdout
        guard spawned == 0 else { return .failed }

        let deadline = Date.now.addingTimeInterval(timeout)
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var outputClosed = false
        var exitStatus: Int32?
        var exitedAt: Date?
        while true {
            if !outputClosed {
                var poller = pollfd(fd: readEnd, events: Int16(POLLIN), revents: 0)
                if poll(&poller, 1, 50) > 0 {
                    let count = read(readEnd, &buffer, buffer.count)
                    if count > 0 {
                        output.append(buffer, count: count)
                    } else if count == 0 || errno != EINTR {
                        outputClosed = true
                    }
                }
            } else if exitStatus == nil {
                usleep(10_000)
            }
            if exitStatus == nil {
                var status: Int32 = 0
                if waitpid(pid, &status, WNOHANG) == pid {
                    exitStatus = status
                    exitedAt = .now
                }
            }
            if outputClosed && exitStatus != nil { break }
            // Exited, but something it started still holds stdout: stop waiting for it shortly after.
            if let exitedAt, Date.now.timeIntervalSince(exitedAt) > 0.5 { break }
            if Date.now >= deadline { break }
        }

        guard let status = exitStatus else {
            kill(-pid, SIGKILL)
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}  // reap it
            return .timedOut
        }
        if !outputClosed { kill(-pid, SIGKILL) }  // stragglers left in its group
        // WIFEXITED && WEXITSTATUS == 0 (the C macros aren't available in Swift).
        guard status & 0x7f == 0, (status >> 8) & 0xff == 0 else { return .failed }
        return .output(String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
