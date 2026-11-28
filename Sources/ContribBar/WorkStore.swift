import AppKit
import Combine
import SwiftUI

/// State for the Work section: whether it's available (via the GitHub CLI), and pull requests.
/// Polls on its own loop — fast while something is running, slow otherwise — separate from contributions.
@MainActor
final class WorkStore: ObservableObject {
    /// Launch with `CONTRIBBAR_DEMO=1` to show the mockups' sample data without gh or the network.
    /// `signed-out` and `mismatch` show those locked states instead.
    static let demo = ProcessInfo.processInfo.environment["CONTRIBBAR_DEMO"].flatMap { ["1", "signed-out", "mismatch"].contains($0) ? $0 : nil }
    static var isDemo: Bool { demo != nil }

    static let fastInterval: Duration = .seconds(20)
    static let slowInterval: Duration = .seconds(5 * 60)

    @Published private(set) var availability: WorkAvailability = .checking
    @Published private(set) var pullRequests = PullRequestLists()
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published var filters = PRFilters.load() {
        didSet {
            guard filters != oldValue else { return }
            filters.save()
            // Only the involves filter changes what's fetched; the rest filter what's already here.
            if filters.involves != oldValue.involves { pollNow() }
        }
    }

    private var cliStatus: GitHubCLI.Status?
    private var contributionsLogin: String?
    private var loop: Task<Void, Never>?
    private var sleeper: Task<Void, Never>?
    private var kickPending = false
    private var wakeObserver: NSObjectProtocol?
    private var subscriptions: Set<AnyCancellable> = []

    init(contributions: ContributionStore) {
        if Self.isDemo {
            loadDemo()
            return
        }
        // Account mismatch depends on whose contributions are shown, which can change at any time.
        contributions.$snapshot
            .map { $0?.login }
            .removeDuplicates()
            .sink { [weak self] login in
                self?.contributionsLogin = login
                self?.updateAvailability()
            }
            .store(in: &subscriptions)
        startLoop()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollNow() }
        }
    }

    // MARK: Derived state

    var sections: PRSections {
        PRSections.make(pullRequests, filters: filters, chosenRepos: ChosenRepos.load())
    }

    /// The single "something is in progress" signal that sets the polling pace.
    /// Phase 2/3 add CI runs and deploys here.
    var isAnythingRunning: Bool {
        sections.yours.contains { $0.ci == .running }
    }

    /// For the mode switch's red dot.
    var hasFailures: Bool { availability.isReady && sections.hasFailures }

    /// Header subtitle: "3 open pull requests · 2 reviews waiting on you".
    var summary: String { Self.summary(sections) }

    nonisolated static func summary(_ sections: PRSections) -> String {
        let open = sections.yours.count
        var text = open == 1 ? "1 open pull request" : "\(open) open pull requests"
        switch sections.reviews.count {
        case 0: break
        case 1: text += " · 1 review waiting on you"
        case let count: text += " · \(count) reviews waiting on you"
        }
        return text
    }

    private var pollInterval: Duration { isAnythingRunning ? Self.fastInterval : Self.slowInterval }

    // MARK: Refreshing

    /// Panel opened: re-check gh while it isn't set up, then refresh data older than ~15 s.
    func refreshIfStale(olderThan seconds: TimeInterval = 15) {
        guard !Self.isDemo else { return }
        if availability.needsSetup || availability == .checking { return checkAgain() }
        guard availability.isReady else { return }
        if let lastUpdated, Date.now.timeIntervalSince(lastUpdated) < seconds { return }
        pollNow()
    }

    /// "Check again": look for gh from scratch (it may have just been installed or signed in), then refresh.
    func checkAgain() {
        guard !Self.isDemo else { return }
        GitHubCLI.resetLookup()
        cliStatus = nil
        pollNow()
    }

    /// Refresh now instead of waiting out the current sleep; the next sleep then uses the current pace.
    /// A refresh already in flight is never cancelled; one more follows right after it.
    func pollNow() {
        guard !Self.isDemo else { return }
        kickPending = true
        sleeper?.cancel()
    }

    private func startLoop() {
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                kickPending = false
                await refresh()
                if kickPending { continue }
                let sleeper = Task { [interval = pollInterval] in _ = try? await Task.sleep(for: interval) }
                self.sleeper = sleeper
                await sleeper.value
            }
        }
    }

    /// Fetches pull requests when Work is ready. gh itself only runs when its state is unknown:
    /// at launch, after "Check again", or after a 401.
    func refresh() async {
        guard !Self.isDemo, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }

        do {
            if cliStatus == nil { try await updateCLIStatus() }
            guard case .signedIn(let account) = cliStatus, availability.isReady else {
                errorMessage = nil
                return
            }
            do {
                try await fetch(token: account.token)
            } catch GitHubClient.ClientError.unauthorized {
                // The cached token was revoked or rotated: read gh's token again, once, then report what we find.
                GitHubCLI.dropCachedToken()
                try await updateCLIStatus()
                guard case .signedIn(let account) = cliStatus, availability.isReady else {
                    errorMessage = nil
                    return
                }
                try await fetch(token: account.token)
            }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func updateCLIStatus() async throws {
        cliStatus = nil
        cliStatus = try await GitHubCLI.status()
        updateAvailability()
    }

    private func fetch(token: String) async throws {
        let client = WorkClient(token: token)
        pullRequests = try await client.fetchPullRequests(includeInvolved: filters.involves)
        lastUpdated = .now
    }

    private func updateAvailability() {
        guard let cliStatus else { return }
        let next = WorkAvailability.resolve(cliStatus, contributionsLogin: contributionsLogin)
        guard next != availability else { return }
        let wasReady = availability.isReady
        availability = next
        // Work just got turned off for another account: don't leave the panel (or menu bar) in Work mode.
        if next.isMismatch, UserDefaults.standard.string(forKey: PanelMode.key) == PanelMode.work.rawValue {
            UserDefaults.standard.set(PanelMode.contributions.rawValue, forKey: PanelMode.key)
        }
        if next.isReady && !wasReady && !isLoading { pollNow() }
    }

    func resetFilters() { filters = .defaults }

    // MARK: Demo

    private func loadDemo() {
        switch Self.demo {
        case "signed-out": availability = .ghSignedOut(path: "/opt/homebrew/bin/gh")
        case "mismatch": availability = .accountMismatch(ghLogin: "mona")
        default: availability = .ready("mona")
        }
        pullRequests = DemoData.pullRequests(now: .now)
        lastUpdated = .now
    }
}

/// Sample data matching `Main.dc.html` and `Filters.dc.html`. Names are fake.
enum DemoData {
    static func pullRequests(now: Date) -> PullRequestLists {
        func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        func url(_ repo: String, _ number: Int) -> URL { URL(string: "https://github.com/\(repo)/pull/\(number)")! }
        func checks(passed: Int, failed: [String] = [], running: [String] = [], repo: String) -> [PRCheck] {
            let log = URL(string: "https://github.com/\(repo)/actions")
            return failed.map { PRCheck(name: $0, state: .failed, url: log, startedAt: ago(20), completedAt: ago(14)) }
                + running.map { PRCheck(name: $0, state: .running, url: log, startedAt: ago(2), completedAt: nil) }
                + (0..<passed).map { PRCheck(name: "check \($0)", state: .passed, url: log, startedAt: ago(30), completedAt: ago(25)) }
        }
        func pr(_ repo: String, _ number: Int, _ title: String, author: String, draft: Bool = false, created: Double,
                updated: Double, decision: ReviewDecision?, adds: Int = 0, dels: Int = 0, checks: [PRCheck],
                requested: Double? = nil) -> PullRequest {
            PullRequest(number: number, title: title, url: url(repo, number), isDraft: draft, createdAt: ago(created),
                        updatedAt: ago(updated), repository: repo, author: author, reviewDecision: decision,
                        mergeable: .mergeable, additions: adds, deletions: dels, checks: checks, checkCount: checks.count,
                        rollupState: nil, reviewRequestedAt: requested.map(ago))
        }

        let authored = [
            pr("mona/contribbar", 42, "Retry transient GraphQL failures with backoff", author: "mona", created: 3000,
               updated: 12, decision: .changesRequested,
               checks: checks(passed: 7, failed: ["test (macos-26)", "lint"], repo: "mona/contribbar")),
            pr("mona/contribbar", 45, "Show a CI status dot in the menu bar", author: "mona", created: 600, updated: 3,
               decision: .reviewRequired, checks: checks(passed: 3, running: ["build"], repo: "mona/contribbar")),
            pr("acme/api", 318, "Bump swift-tools-version to 6.2", author: "mona", created: 1500, updated: 60,
               decision: .approved, checks: checks(passed: 14, repo: "acme/api")),
            pr("mona/contribbar", 47, "Draft: Deploys tab", author: "mona", draft: true, created: 200, updated: 90,
               decision: .reviewRequired, checks: []),
        ]
        let direct = [
            pr("acme/web", 1204, "Cache contribution snapshots on disk", author: "dkim", created: 4000, updated: 240,
               decision: .reviewRequired, adds: 212, dels: 48, checks: checks(passed: 6, running: ["e2e"], repo: "acme/web"),
               requested: 2 * 24 * 60 + 30),
            pr("acme/web", 1211, "Fix popover clipping on external displays", author: "lena", created: 400, updated: 50,
               decision: .reviewRequired, adds: 9, dels: 3, checks: checks(passed: 8, repo: "acme/web"), requested: 5 * 60),
        ]
        let teamOnly = (1...6).map { index in
            pr("acme/platform", 880 + index, "Team review request \(index)", author: "octo\(index)", created: Double(600 * index),
               updated: Double(60 * index), decision: .reviewRequired, adds: 10 * index, dels: index,
               checks: checks(passed: 4, repo: "acme/platform"), requested: Double(300 * index))
        }
        let involved = [
            pr("acme/web", 1190, "Move settings into a sheet", author: "lena", created: 9000, updated: 180,
               decision: .approved, adds: 120, dels: 64, checks: checks(passed: 8, repo: "acme/web")),
        ]
        return PullRequestLists(authored: authored, assigned: [], directReviewRequests: direct,
                                allReviewRequests: direct + teamOnly, involved: involved)
    }
}
