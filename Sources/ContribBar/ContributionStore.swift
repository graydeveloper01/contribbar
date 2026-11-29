import AppKit
import SwiftUI

/// Where the current data came from — shown in Settings so it's clear what's being used.
enum DataSource: Equatable {
    case api(TokenSource)  // GraphQL API with a token
    case publicProfile  // github.com public graph, no token
    case publicFallback(TokenSource)  // have a token, but the API kept failing — public graph for now
}

@MainActor
final class ContributionStore: ObservableObject {
    static let usernameKey = "githubUsername"
    /// Test seam: lets a harness substitute a client (e.g. one whose responses are stubbed).
    static var makeClient: (String) -> GitHubClient = { GitHubClient(token: $0) }

    @Published private(set) var snapshot: ContributionSnapshot?
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var tokenSource: TokenSource?
    @Published private(set) var dataSource: DataSource?
    @Published private(set) var username: String?
    /// gh didn't answer the last time it was asked (a Keychain prompt left open, say). The regular loop doesn't ask
    /// it again; opening the panel or refreshing does, as for Work.
    private(set) var ghTimedOut = false

    static let ghTimedOutMessage = "GitHub CLI didn't respond. Check again or refresh."
    private static let refreshInterval: Duration = .seconds(10 * 60)
    private let defaults: UserDefaults
    /// Test seams: where the token comes from, and the client it's used with.
    private let resolveToken: @Sendable (_ askGH: Bool) async -> TokenStore.Resolution
    private let clientMaker: ((String) -> GitHubClient)?
    private var loop: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    /// A sooner refresh while the network is down (just woke, or launched at login before Wi-Fi joined).
    private var offlineRetry: Task<Void, Never>?
    private var offlineAttempts = 0

    /// - Parameter polls: refresh now and every 10 minutes, and after waking (off in tests).
    init(defaults: UserDefaults = .standard,
         resolveToken: @escaping @Sendable (_ askGH: Bool) async -> TokenStore.Resolution = { await TokenStore.resolve(askGH: $0) },
         makeClient: ((String) -> GitHubClient)? = nil,
         polls: Bool = true) {
        self.defaults = defaults
        self.resolveToken = resolveToken
        clientMaker = makeClient
        username = defaults.string(forKey: Self.usernameKey)
        if WorkStore.isDemo {
            loadDemo()
            return
        }
        guard polls else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh(background: true)
                try? await Task.sleep(for: Self.refreshInterval)
            }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // The network is rarely back the moment the Mac wakes.
            Task { @MainActor in
                try? await Task.sleep(for: GitHubClient.wakeDelay)
                await self?.refresh(background: true)
            }
        }
    }

    /// Panel opened: refresh if the data is old, or gh didn't answer last time (it may be waiting on a Keychain prompt).
    func refreshIfStale(olderThan seconds: TimeInterval = 60) async {
        guard !ghTimedOut, let fetched = snapshot?.fetchedAt,
              Date.now.timeIntervalSince(fetched) < seconds
        else { return await refresh() }
    }

    /// Source order: a token (Keychain, then `gh`) uses the official API — for `username` if set,
    /// otherwise the token's own account. With no token, a username falls back to the public profile graph.
    /// - Parameter background: the regular loop (or waking), which doesn't run gh again right after it didn't answer.
    func refresh(background: Bool = false) async {
        guard !WorkStore.isDemo, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }

        let askGH = !(background && ghTimedOut)
        let resolution = await Task.detached(priority: .userInitiated) { [resolveToken] in await resolveToken(askGH) }.value
        let resolved: ResolvedToken?
        switch resolution {
        case .token(let token): resolved = token
        case .none: resolved = nil
        case .ghTimedOut:
            // Unknown, not signed out: keep what's shown (and where it came from) rather than ask for a username.
            ghTimedOut = true
            errorMessage = Self.ghTimedOutMessage
            return
        }
        ghTimedOut = false
        tokenSource = resolved?.source

        do {
            if let resolved {
                let client = (clientMaker ?? Self.makeClient)(resolved.token)
                do {
                    snapshot = try await client.fetchSnapshot(login: username)  // retries transient failures itself
                    dataSource = .api(resolved.source)
                } catch where GitHubClient.isTransient(error) {
                    // The API is still failing after retries: show the same account's public graph instead.
                    guard let login = await fallbackLogin(client) else { throw error }
                    snapshot = try await PublicContributions.fetchSnapshot(login: login)
                    dataSource = .publicFallback(resolved.source)
                }
            } else if let username {
                snapshot = try await PublicContributions.fetchSnapshot(login: username)
                dataSource = .publicProfile
            } else {
                dataSource = nil
                errorMessage = "Add your GitHub username in Settings to get started."
                return
            }
            errorMessage = nil
            retrySoonIfOffline(nil)
        } catch {
            errorMessage = error.localizedDescription
            retrySoonIfOffline(error)
        }
    }

    /// Offline errors get another try in ~10 s (backing off) instead of at the next 10-minute refresh.
    private func retrySoonIfOffline(_ error: Error?) {
        offlineRetry?.cancel()
        offlineRetry = nil
        guard let error, GitHubClient.isOffline(error) else {
            offlineAttempts = 0
            return
        }
        let delay = GitHubClient.offlineRetryDelay(attempt: offlineAttempts)
        offlineAttempts += 1
        offlineRetry = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            offlineRetry = nil  // so the refresh below doesn't cancel the task it runs in
            await refresh()
        }
    }

    /// Whose public graph to fall back to: the chosen username, else the account we last showed,
    /// else ask GitHub who owns the token (a cheap REST call that usually works when GraphQL is struggling).
    private func fallbackLogin(_ client: GitHubClient) async -> String? {
        if let username { return username }
        if let login = snapshot?.login { return login }
        return try? await client.viewerLogin()
    }

    /// GitHub usernames: 1–39 letters, digits or single hyphens, not starting or ending with a hyphen.
    static func isValidUsername(_ name: String) -> Bool {
        name.wholeMatch(of: #/[A-Za-z0-9](?:[A-Za-z0-9]|-(?=[A-Za-z0-9])){0,38}/#) != nil
    }

    /// Pass nil or an empty string to clear it and go back to the token's own account.
    func setUsername(_ name: String?) async {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "@"))
        let value = (trimmed?.isEmpty ?? true) ? nil : trimmed
        guard value != username else { return }
        username = value
        defaults.set(value, forKey: Self.usernameKey)
        snapshot = nil  // don't keep showing the previous account's graph
        await refresh()
    }

    func saveToken(_ token: String) async throws {
        guard !WorkStore.isDemo else { return }  // the Keychain item is the real app's
        try TokenStore.save(token)
        await refresh()
    }

    func clearToken() async {
        guard !WorkStore.isDemo else { return }
        TokenStore.clear()
        await refresh()
    }

    /// Demo mode (`CONTRIBBAR_DEMO`) never reads a token, runs gh or touches the network: sample contributions for
    /// the Work demo's account, or someone else's (a typed username) for the account-mismatch demo.
    private func loadDemo() {
        let mismatch = WorkStore.demo == "mismatch"
        if mismatch { username = "torvalds" }
        tokenSource = .ghCLI
        dataSource = .api(.ghCLI)
        snapshot = DemoData.contributions(login: mismatch ? "torvalds" : "mona", now: .now)
    }
}

extension DemoData {
    /// A year of made-up but plausible activity: busier on weekdays, the same every launch.
    static func contributions(login: String, now: Date) -> ContributionSnapshot {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        var seed: UInt64 = 0x2545_F491_4F6C_DD1D
        func next() -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(seed >> 33)
        }
        var days: [ContributionDay] = []
        for offset in stride(from: 364, through: 0, by: -1) {
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { continue }
            let weekend = calendar.isDateInWeekend(date)
            let roll = next() % 100
            let count = roll < (weekend ? 70 : 20) ? 0 : 1 + next() % (weekend ? 4 : 14)
            let level: ContributionLevel = switch count {
            case 0: .none
            case 1...3: .first
            case 4...6: .second
            case 7...9: .third
            default: .fourth
            }
            days.append(ContributionDay(date: DayFormat.string(date), contributionCount: count, contributionLevel: level))
        }
        return ContributionSnapshot(login: login, totalContributions: days.reduce(0) { $0 + $1.contributionCount },
                                    weeks: [ContributionWeek(contributionDays: days)], fetchedAt: now)
    }
}
