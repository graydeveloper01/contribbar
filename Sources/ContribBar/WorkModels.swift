import Foundation

// MARK: - Availability

/// Whether the Work section (pull requests, CI, deploys) can be shown, and if not, why.
enum WorkAvailability: Equatable, Sendable {
    /// Before the first gh check finishes (or while it can't reach GitHub): neither locked nor ready yet.
    case checking
    case ghNotInstalled
    case ghSignedOut(path: String)
    case missingRepoScope(path: String, login: String)
    /// Contributions show another account (a typed username or someone else's Keychain token).
    case accountMismatch(ghLogin: String)
    case ready(String)

    var isReady: Bool { if case .ready = self { true } else { false } }
    var readyLogin: String? { if case .ready(let login) = self { login } else { nil } }
    var isMismatch: Bool { if case .accountMismatch = self { true } else { false } }
    /// States 1–3: shown as the gh setup checklist.
    var needsSetup: Bool {
        switch self {
        case .ghNotInstalled, .ghSignedOut, .missingRepoScope: true
        default: false
        }
    }

    var ghPath: String? {
        switch self {
        case .ghSignedOut(let path), .missingRepoScope(let path, _): path
        default: nil
        }
    }

    /// Pure decision from gh's state and the login Contributions is showing (nil until its first load).
    static func resolve(_ status: GitHubCLI.Status, contributionsLogin: String?) -> WorkAvailability {
        switch status {
        case .notInstalled: return .ghNotInstalled
        case .signedOut(let path): return .ghSignedOut(path: path)
        case .timedOut: return .checking  // no answer isn't "signed out"; the panel offers Check again
        case .signedIn(let account):
            if let shown = contributionsLogin, shown.caseInsensitiveCompare(account.login) != .orderedSame {
                return .accountMismatch(ghLogin: account.login)
            }
            guard account.canReadPrivateRepos else { return .missingRepoScope(path: account.path, login: account.login) }
            return .ready(account.login)
        }
    }

    /// The disabled Work button's tooltip, naming what actually shows the other account in Contributions.
    static func mismatchReason(ghLogin: String, username: String?, tokenSource: TokenSource?) -> String {
        let fix = if username != nil {
            "Clear the username in Settings to turn them on."
        } else if tokenSource == .keychain {
            "Remove the saved token in Settings to turn them on."
        } else {
            // Contributions also use gh's token, so gh's account just changed and one side hasn't caught up.
            "Your GitHub CLI account just changed. Refresh to catch up."
        }
        return "Pull requests, CI and deploys use your GitHub CLI account (@\(ghLogin)). \(fix)"
    }
}

// MARK: - Panel mode and tabs

enum PanelMode: String, CaseIterable, Identifiable {
    case contributions, work

    static let key = "panelMode"  // must match `UserDefaults.panelMode`, which is observed via KVO
    var id: Self { self }
}

enum WorkTab: String, CaseIterable, Identifiable {
    case pullRequests = "Pull Requests"
    case ci = "CI"
    case deploys = "Deploys"

    static let key = "workTab"
    var id: Self { self }
}

// MARK: - Pull requests

/// One status check on a PR's head commit: a GitHub Actions/App check run, or a commit status.
struct PRCheck: Hashable, Sendable {
    enum State: Sendable { case failed, running, passed, skipped }

    /// A check that's in progress (or a commit status that's pending) stops counting as live after this long:
    /// it's most likely stuck (an offline self-hosted runner, a status nobody will ever report).
    static let staleAfter: TimeInterval = 3 * 3600

    let name: String
    let state: State
    let url: URL?
    let startedAt: Date?
    let completedAt: Date?
    /// Actually executing: an `IN_PROGRESS` check run, or a `PENDING` commit status. Queued, waiting
    /// (environment approval) and `EXPECTED` checks are `.running` too, but nothing is happening yet.
    var isInProgress = false

    /// In progress and started recently. Only these drive fast polling and the menu bar's spinner.
    func isLive(now: Date) -> Bool {
        guard isInProgress, let startedAt else { return false }
        return now.timeIntervalSince(startedAt) < Self.staleAfter
    }

    /// Check run `status`/`conclusion` → state. Cancelled and timed-out runs count as failures, as on github.com;
    /// stale (abandoned for weeks) and skipped ones don't block anything.
    static func checkRunState(status: String, conclusion: String?) -> State {
        guard status == "COMPLETED" else { return .running }  // QUEUED, IN_PROGRESS, WAITING, PENDING, REQUESTED
        switch conclusion {
        case "SUCCESS", "NEUTRAL": return .passed
        case "SKIPPED", "STALE", nil: return .skipped
        default: return .failed  // FAILURE, TIMED_OUT, CANCELLED, ACTION_REQUIRED, STARTUP_FAILURE
        }
    }

    /// Commit status `state` → state. EXPECTED is a required status that hasn't reported yet.
    static func statusContextState(_ state: String) -> State {
        switch state {
        case "SUCCESS": .passed
        case "PENDING", "EXPECTED": .running
        default: .failed  // FAILURE, ERROR
        }
    }
}

/// A PR's checks rolled up, ordered by how much attention they need.
enum CIStatus: Int, Comparable, Sendable {
    case none, passed, running, failed

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// failed > running > passed > none. Only the first 50 checks are fetched, so GitHub's own rollup state
    /// sets the floor: a failure (or a pending check) past those 50 still counts.
    static func of(_ checks: [PRCheck], rollupState: String?) -> CIStatus {
        let fromChecks: CIStatus =
            if checks.contains(where: { $0.state == .failed }) { .failed }
            else if checks.contains(where: { $0.state == .running }) { .running }
            else if checks.contains(where: { $0.state == .passed || $0.state == .skipped }) { .passed }
            else { .none }
        let fromRollup: CIStatus = switch rollupState {
        case "FAILURE", "ERROR": .failed
        case "PENDING", "EXPECTED": .running
        case "SUCCESS": .passed
        default: .none
        }
        return max(fromChecks, fromRollup)
    }
}

enum ReviewDecision: String, Sendable {
    case approved = "APPROVED"
    case changesRequested = "CHANGES_REQUESTED"
    case reviewRequired = "REVIEW_REQUIRED"
}

enum Mergeable: String, Sendable {
    case mergeable = "MERGEABLE"
    case conflicting = "CONFLICTING"
    case unknown = "UNKNOWN"
}

/// The chip on one of your PRs.
enum ReviewChip: Equatable, Sendable {
    enum Tone { case failure, success, neutral }

    case draft, changesRequested, conflicts, readyToMerge, approved, reviewPending

    var title: String {
        switch self {
        case .draft: "Draft"
        case .changesRequested: "Changes requested"
        case .conflicts: "Conflicts"
        case .readyToMerge: "Ready to merge"
        case .approved: "Approved"
        case .reviewPending: "Review pending"
        }
    }

    var tone: Tone {
        switch self {
        case .changesRequested, .conflicts: .failure
        case .readyToMerge, .approved: .success
        case .draft, .reviewPending: .neutral
        }
    }

    /// Most actionable first. A nil review decision means the repo doesn't require reviews, so no chip
    /// unless something else (draft, conflicts) applies. Ready to merge needs no checks or all passing.
    static func of(isDraft: Bool, decision: ReviewDecision?, mergeable: Mergeable, ci: CIStatus) -> ReviewChip? {
        if isDraft { return .draft }
        if decision == .changesRequested { return .changesRequested }
        if mergeable == .conflicting { return .conflicts }
        switch decision {
        case .approved:
            return mergeable == .mergeable && (ci == .passed || ci == .none) ? .readyToMerge : .approved
        case .reviewRequired: return .reviewPending
        case .changesRequested, nil: return nil
        }
    }
}

struct PullRequest: Identifiable, Hashable, Sendable {
    let number: Int
    let title: String
    let url: URL
    let isDraft: Bool
    let createdAt: Date
    let updatedAt: Date
    let repository: String  // owner/name
    let author: String?  // nil for deleted ("ghost") accounts
    let reviewDecision: ReviewDecision?
    let mergeable: Mergeable
    let additions: Int
    let deletions: Int
    // Variables so a poll with a partial error can keep the last known checks or request time.
    var checks: [PRCheck]
    /// All checks on the head commit; can exceed `checks.count` when there are more than were fetched.
    var checkCount: Int
    var rollupState: String?
    /// When the request that put this PR in your queue was made (see `ReviewRequests.requestedAt`).
    var reviewRequestedAt: Date?
    /// The head commit, whose workflow runs the CI tab shows.
    var headSHA: String?
    var headRefName: String?
    /// Its checks errored and never loaded this session, so `checks` stand in for unknown ones.
    var checksIncomplete = false

    var id: URL { url }
    var ci: CIStatus { CIStatus.of(checks, rollupState: rollupState) }
    var chip: ReviewChip? { ReviewChip.of(isDraft: isDraft, decision: reviewDecision, mergeable: mergeable, ci: ci) }
    var failedChecks: [PRCheck] { checks.filter { $0.state == .failed } }
    /// Checks executing right now (not queued, waiting or stuck), which keep polling fast and the menu bar spinning.
    func liveChecks(now: Date) -> [PRCheck] { checks.filter { $0.isLive(now: now) } }
    /// Checks pending, but none executing now (queued, waiting for approval, or stuck).
    func isQueued(now: Date) -> Bool { ci == .running && liveChecks(now: now).isEmpty }
    /// Where the Log button goes: the first failing check's page, else the PR's checks tab.
    var failingLogURL: URL? {
        guard ci == .failed else { return nil }
        return failedChecks.lazy.compactMap(\.url).first(where: WebLink.isSafe) ?? url.appending(path: "checks")
    }
}

/// Working out how long a review request has been waiting.
enum ReviewRequests {
    enum Reviewer: Hashable, Sendable {
        /// Lowercased login.
        case user(String)
        /// `org/team-slug`, lowercased.
        case team(String)
    }

    struct Event: Sendable {
        let at: Date
        /// nil for reviewers the token can't see (or bots and mannequins).
        let reviewer: Reviewer?
    }

    /// - Parameters:
    ///   - events: the PR's latest review-request events.
    ///   - pending: who's still requested now; nil if unknown.
    /// - Returns: your own request's latest time if you're asked by name; else, for a request through a team,
    ///   each still-requested team's latest request and the longest-waiting of those; else the earliest
    ///   request still pending (or the earliest seen). Never simply the newest request to anyone.
    static func requestedAt(events: [Event], pending: Set<Reviewer>?, viewer: String) -> Date? {
        func isPending(_ reviewer: Reviewer) -> Bool { pending?.contains(reviewer) ?? true }
        let events = events.sorted { $0.at < $1.at }
        let me = Reviewer.user(viewer.lowercased())
        if isPending(me), let mine = events.last(where: { $0.reviewer == me }) { return mine.at }

        var latestByTeam: [Reviewer: Date] = [:]
        for event in events {
            guard let team = event.reviewer, case .team = team, isPending(team) else { continue }
            latestByTeam[team] = event.at
        }
        if let longest = latestByTeam.values.min() { return longest }

        let stillPending = events.first { $0.reviewer.map(isPending) ?? false }
        return (stillPending ?? events.first)?.at
    }
}

/// The raw PR lists from one GraphQL request, before filters are applied.
struct PullRequestLists: Sendable, Equatable {
    var authored: [PullRequest] = []
    var assigned: [PullRequest] = []
    /// Requested from you by name (`user-review-requested:@me`).
    var directReviewRequests: [PullRequest] = []
    /// Requested from you or one of your teams (`review-requested:@me`).
    var allReviewRequests: [PullRequest] = []
    /// Only fetched while the "Mentions and threads I'm in" filter is on.
    var involved: [PullRequest]?

    /// Review requests that reach you only through a team.
    var teamOnlyReviewRequests: [PullRequest] {
        let direct = Set(directReviewRequests.map(\.id))
        return allReviewRequests.filter { !direct.contains($0.id) }
    }
}

// MARK: - Filters

/// The PR filter menu's choices, remembered in UserDefaults.
struct PRFilters: Codable, Equatable, Sendable {
    static let key = "prFilters"
    static let defaults = PRFilters()

    var authored = true
    var assigned = true
    var includeDrafts = true
    var requestedFromMe = true
    var requestedFromTeams = false
    var involves = false
    var onlyChosenRepos = false

    var isDefault: Bool { self == .defaults }

    static func load(from store: UserDefaults = .standard) -> PRFilters {
        store.data(forKey: key).flatMap { try? JSONDecoder().decode(PRFilters.self, from: $0) } ?? .defaults
    }

    func save(to store: UserDefaults = .standard) {
        if isDefault {
            store.removeObject(forKey: Self.key)
        } else if let data = try? JSONEncoder().encode(self) {
            store.set(data, forKey: Self.key)
        }
    }

    // Missing keys (from an older version) fall back to the defaults instead of failing the whole decode.
    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = PRFilters.defaults
        authored = try c.decodeIfPresent(Bool.self, forKey: .authored) ?? d.authored
        assigned = try c.decodeIfPresent(Bool.self, forKey: .assigned) ?? d.assigned
        includeDrafts = try c.decodeIfPresent(Bool.self, forKey: .includeDrafts) ?? d.includeDrafts
        requestedFromMe = try c.decodeIfPresent(Bool.self, forKey: .requestedFromMe) ?? d.requestedFromMe
        requestedFromTeams = try c.decodeIfPresent(Bool.self, forKey: .requestedFromTeams) ?? d.requestedFromTeams
        involves = try c.decodeIfPresent(Bool.self, forKey: .involves) ?? d.involves
        onlyChosenRepos = try c.decodeIfPresent(Bool.self, forKey: .onlyChosenRepos) ?? d.onlyChosenRepos
    }
}

/// UserDefaults key for the repos the user picked (owner/name), shared with the CI and Deploys tabs.
enum ChosenRepos {
    static let key = "chosenRepos"

    static func load(from store: UserDefaults = .standard) -> [String] {
        store.stringArray(forKey: key) ?? []
    }
}

/// What the Pull Requests tab shows, after filters and sorting.
struct PRSections: Equatable, Sendable {
    var yours: [PullRequest] = []
    var reviews: [PullRequest] = []
    /// nil when the "Mentions and threads I'm in" filter is off.
    var involving: [PullRequest]?
    /// Shown next to "Requested from my teams" in the filter menu, whether or not it's on.
    var teamOnlyCount = 0

    var hasFailures: Bool { yours.contains { $0.ci == .failed } }
    var isEmpty: Bool { yours.isEmpty && reviews.isEmpty && (involving?.isEmpty ?? true) }

    /// `chosenRepos` only applies with "Only my chosen repos" on, and only once some are chosen.
    static func make(_ lists: PullRequestLists, filters: PRFilters, chosenRepos: [String]) -> PRSections {
        let chosen = Set(chosenRepos.map { $0.lowercased() })
        func keep(_ pr: PullRequest) -> Bool {
            if pr.isDraft && !filters.includeDrafts { return false }
            if filters.onlyChosenRepos && !chosen.isEmpty && !chosen.contains(pr.repository.lowercased()) { return false }
            return true
        }

        let teamOnly = lists.teamOnlyReviewRequests
        var yours = (filters.authored ? lists.authored : []) + (filters.assigned ? lists.assigned : [])
        var reviews = (filters.requestedFromMe ? lists.directReviewRequests : []) + (filters.requestedFromTeams ? teamOnly : [])
        yours = unique(yours).filter(keep)
        let yourIDs = Set(yours.map(\.id))
        reviews = unique(reviews).filter { keep($0) && !yourIDs.contains($0.id) }

        var involving: [PullRequest]?
        if filters.involves {
            let shown = yourIDs.union(reviews.map(\.id))
            involving = unique(lists.involved ?? []).filter { keep($0) && !shown.contains($0.id) }
        }

        return PRSections(
            yours: sortYours(yours),
            reviews: sortReviews(reviews),
            involving: involving.map { $0.sorted { $0.updatedAt > $1.updatedAt } },
            teamOnlyCount: teamOnly.filter(keep).count
        )
    }

    /// Worst first (failed › running › passed › no checks), drafts after everything else,
    /// then most recently updated.
    static func sortYours(_ prs: [PullRequest]) -> [PullRequest] {
        prs.sorted { a, b in
            if a.isDraft != b.isDraft { return !a.isDraft }
            if a.ci != b.ci { return a.ci > b.ci }
            return a.updatedAt > b.updatedAt
        }
    }

    /// Whoever has been waiting longest first.
    static func sortReviews(_ prs: [PullRequest]) -> [PullRequest] {
        prs.sorted { ($0.reviewRequestedAt ?? $0.createdAt) < ($1.reviewRequestedAt ?? $1.createdAt) }
    }

    private static func unique(_ prs: [PullRequest]) -> [PullRequest] {
        var seen = Set<URL>()
        return prs.filter { seen.insert($0.id).inserted }
    }
}

// MARK: - Formatting

enum RelativeAge {
    /// "just now", "12m ago", "5h ago", "1 day ago", "2 days ago".
    static func string(from date: Date, now: Date = .now) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return "just now"
        case ..<3600: return "\(Int(seconds / 60))m ago"
        case ..<86_400: return "\(Int(seconds / 3600))h ago"
        default:
            let days = Int(seconds / 86_400)
            return days == 1 ? "1 day ago" : "\(days) days ago"
        }
    }
}
