import Foundation

// MARK: - Runs

/// One GitHub Actions workflow run, from `GET /repos/{o}/{r}/actions/runs`.
struct CIRun: Identifiable, Hashable, Sendable {
    enum State: Hashable, Sendable {
        case queued
        /// Held by an environment's protection rules.
        case waiting
        case running
        case completed(conclusion: String?)
    }

    let id: Int
    let attempt: Int
    let repository: String  // owner/name
    let workflowID: Int
    let workflowName: String
    let branch: String?
    let headSHA: String
    let state: State
    let createdAt: Date
    /// Start of the latest attempt (`run_started_at`), so re-runs time from their own start.
    let startedAt: Date
    let updatedAt: Date
    let url: URL
    /// Set when the run was found through one of your open PRs.
    var pullRequest: Int?
    var jobs: CIJobSummary?
    /// Median of recent successful runs of the same workflow, when known.
    var typical: TimeInterval?
    /// `.github/workflows/release.yml`, for the Deploys tab's "via release.yml".
    var workflowPath: String? = nil
    /// Kept from an earlier poll (its fetch failed, or its repo wasn't checked this time): still shown,
    /// but it doesn't keep polling fast or count toward the menu bar's countdown.
    var isStale = false

    var workflow: WorkflowKey { WorkflowKey(repository: repository, workflowID: workflowID) }
    var isActive: Bool { state == .queued || state == .waiting || state == .running }

    /// Executing and started recently: counts toward the countdown, the spinner and fast polling.
    /// One "in progress" for hours is most likely stuck.
    func isLive(now: Date) -> Bool {
        state == .running && now.timeIntervalSince(startedAt) < PRCheck.staleAfter
    }

    /// Live, or queued in the last half hour (it should start any moment). Queued for longer (an offline
    /// self-hosted runner) or waiting for an environment approval doesn't make polling faster.
    func keepsPollingFast(now: Date) -> Bool {
        !isStale && (isLive(now: now) || (state == .queued && now.timeIntervalSince(createdAt) < 30 * 60))
    }

    /// API `status`/`conclusion` → state. `requested` and `pending` haven't reached a runner yet.
    static func state(status: String, conclusion: String?) -> State {
        switch status {
        case "in_progress": .running
        case "waiting": .waiting
        case "completed": .completed(conclusion: conclusion)
        default: .queued  // queued, requested, pending
        }
    }

    /// Counted as failed: failure, timeout and startup failure, plus a cancellation caused by a failing job
    /// (fail-fast). A plain cancellation (by hand, or superseded by a newer push) isn't a failure.
    var isFailure: Bool {
        guard case .completed(let conclusion) = state else { return false }
        switch conclusion {
        case "failure", "timed_out", "startup_failure": return true
        case "cancelled": return jobs?.hasFailedJob ?? false
        default: return false
        }
    }

    /// A cancelled run might hide a failure; only its jobs can tell.
    var mightBeFailure: Bool {
        if case .completed("cancelled") = state { return jobs == nil }
        return false
    }

    var isSuccess: Bool { state == .completed(conclusion: "success") }
}

/// Identifies a workflow across refreshes (for typical durations).
struct WorkflowKey: Hashable, Sendable {
    let repository: String
    let workflowID: Int
}

// MARK: - Jobs

/// One job from `GET …/actions/runs/{id}/jobs`.
struct CIJob: Decodable, Hashable, Sendable {
    struct Step: Decodable, Hashable, Sendable {
        let name: String
        let status: String
        let conclusion: String?
        let number: Int
    }

    let name: String
    let status: String
    let conclusion: String?
    let htmlURL: URL?
    let steps: [Step]?

    enum CodingKeys: String, CodingKey {
        case name, status, conclusion, steps
        case htmlURL = "html_url"
    }
}

/// What a run's jobs add to its row: where a running run is, or what a failed one broke.
struct CIJobSummary: Hashable, Sendable {
    /// The job running now, or the one that failed.
    var jobName: String?
    var stepName: String?
    /// 1-based position of `stepName` among the job's steps.
    var stepIndex: Int?
    var stepCount: Int?
    /// The failed job's page (the Log button).
    var logURL: URL?
    var hasFailedJob = false

    private static let failedConclusions: Set<String> = ["failure", "timed_out", "startup_failure"]

    static func make(_ jobs: [CIJob]) -> CIJobSummary {
        if let failed = jobs.first(where: { failedConclusions.contains($0.conclusion ?? "") }) {
            let steps = failed.steps ?? []
            let step = steps.first { failedConclusions.contains($0.conclusion ?? "") }
            return CIJobSummary(jobName: failed.name, stepName: step?.name, logURL: failed.htmlURL, hasFailedJob: true)
        }
        guard let job = jobs.first(where: { $0.status == "in_progress" }) ?? jobs.first(where: { $0.status != "completed" }) else {
            return CIJobSummary()
        }
        let steps = (job.steps ?? []).sorted { $0.number < $1.number }
        // The step in progress; between steps, the next one that hasn't started.
        let index = steps.firstIndex { $0.status == "in_progress" } ?? steps.firstIndex { $0.status != "completed" }
        return CIJobSummary(
            jobName: job.name,
            stepName: index.map { steps[$0].name },
            stepIndex: index.map { $0 + 1 },
            stepCount: steps.isEmpty ? nil : steps.count
        )
    }
}

// MARK: - Estimates

/// How long runs usually take, and how far along a running one is. Pure, so it's tested.
enum RunEstimate {
    enum Progress: Equatable {
        /// Under the usual time: `fraction` of it is done.
        case remaining(TimeInterval, fraction: Double)
        case over(TimeInterval)
        /// No history to compare with.
        case elapsed(TimeInterval)
    }

    static func median(_ values: [TimeInterval]) -> TimeInterval? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }

    /// Typical duration from successful runs: `updated_at − run_started_at`, ignoring nonsense values.
    static func typical(_ runs: [(startedAt: Date, updatedAt: Date)]) -> TimeInterval? {
        median(runs.map { $0.updatedAt.timeIntervalSince($0.startedAt) }.filter { $0 > 0 && $0 < 24 * 3600 })
    }

    static func progress(elapsed: TimeInterval, typical: TimeInterval?) -> Progress {
        let elapsed = max(0, elapsed)
        guard let typical, typical > 0 else { return .elapsed(elapsed) }
        if elapsed > typical { return .over(elapsed - typical) }
        return .remaining(typical - elapsed, fraction: elapsed / typical)
    }

    /// "~53 s left", "~2 min left".
    static func remainingLabel(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return "~\(max(s, 1)) s left" }
        return "~\(Int((seconds / 60).rounded())) min left"
    }

    /// "1m 10s over usual", "40s over usual".
    static func overLabel(_ seconds: TimeInterval) -> String { "\(duration(seconds)) over usual" }

    /// "4m 05s", "53s", "1h 02m".
    static func duration(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(String(format: "%02d", s % 60))s" }
        return "\(s / 3600)h \(String(format: "%02d", s % 3600 / 60))m"
    }

    /// Menu bar and queue timers: "0:53", "12:04".
    static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded()))
        return "\(s / 60):\(String(format: "%02d", s % 60))"
    }

    /// Menu bar, once late: "1m over" (never "0m").
    static func shortOver(_ seconds: TimeInterval) -> String { "\(max(1, Int((seconds / 60).rounded())))m over" }
}

// MARK: - The CI tab

/// What the CI tab shows, from every watched run (your PRs' head commits plus chosen repos' default branches).
struct CISummary: Equatable, Sendable {
    /// Running, queued and waiting runs, then today's failures that haven't been fixed by a newer run.
    var rows: [CIRun] = []
    var running = 0
    var queued = 0
    var failedToday = 0
    var startedToday = 0
    /// Median of the watched workflows' typical durations.
    var typicalBuild: TimeInterval?

    var isEmpty: Bool { rows.isEmpty }

    /// `repository` narrows everything to one repo (the tab's repo menu); nil is all repos.
    static func make(_ runs: [CIRun], repository: String? = nil, now: Date, calendar: Calendar = .current) -> CISummary {
        let watched = runs.filter { repository == nil || $0.repository == repository }
        let startOfDay = calendar.startOfDay(for: now)
        let today = watched.filter { $0.startedAt >= startOfDay }

        // A failure stays listed until a newer run of the same workflow on the same branch succeeds.
        func lane(_ run: CIRun) -> String { "\(run.repository)|\(run.workflowID)|\(run.branch ?? run.headSHA)" }
        var fixed = Set<Int>()
        for run in watched where run.isFailure {
            if watched.contains(where: { lane($0) == lane(run) && $0.isSuccess && $0.createdAt > run.createdAt }) {
                fixed.insert(run.id)
            }
        }

        let active = watched.filter(\.isActive).sorted(by: activeOrder(now: now))
        let failures = today.filter { $0.isFailure && !fixed.contains($0.id) }.sorted { $0.updatedAt > $1.updatedAt }

        var typicals: [WorkflowKey: TimeInterval] = [:]
        for run in watched { if let typical = run.typical { typicals[run.workflow] = typical } }

        return CISummary(
            rows: active + failures,
            running: watched.count(where: { $0.state == .running }),
            queued: watched.count(where: { $0.state == .queued || $0.state == .waiting }),
            failedToday: today.count(where: \.isFailure),
            startedToday: today.count,
            typicalBuild: RunEstimate.median(Array(typicals.values))
        )
    }

    /// Running before queued; among running, the one finishing soonest first (late ones after on-time ones).
    private static func activeOrder(now: Date) -> (CIRun, CIRun) -> Bool {
        { a, b in
            if (a.state == .running) != (b.state == .running) { return a.state == .running }
            return (finishOrder(a, now: now), a.startedAt) < (finishOrder(b, now: now), b.startedAt)
        }
    }

    /// Seconds until a running run should finish; late ones and those without an estimate sort after.
    static func finishOrder(_ run: CIRun, now: Date) -> Double {
        switch RunEstimate.progress(elapsed: now.timeIntervalSince(run.startedAt), typical: run.typical) {
        case .remaining(let left, _): left
        case .over(let over): 1_000_000 + over
        case .elapsed: 2_000_000
        }
    }

    /// Header subtitle on the CI tab: "2 runs in progress · 1 queued · 1 failed today".
    var subtitle: String {
        var parts = [running == 1 ? "1 run in progress" : "\(running) runs in progress"]
        if queued > 0 { parts.append("\(queued) queued") }
        if failedToday > 0 { parts.append("\(failedToday) failed today") }
        return parts.joined(separator: " · ")
    }

    /// Repos in the tab's repo menu: every repo with a run, alphabetically.
    static func repositories(_ runs: [CIRun]) -> [String] {
        Array(Set(runs.map(\.repository))).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

// MARK: - Chosen repos

/// One of your repos, for the chosen-repos picker.
struct RepoInfo: Identifiable, Hashable, Sendable {
    let nameWithOwner: String
    let pushedAt: Date?
    let defaultBranch: String?
    let hasWorkflows: Bool
    let hasDeployments: Bool

    var id: String { nameWithOwner }
    var owner: Substring { nameWithOwner.split(separator: "/").first ?? "" }
    var name: Substring { nameWithOwner.split(separator: "/").dropFirst().first ?? Substring(nameWithOwner) }
}

/// The repo list from the last fetch.
struct RepoList: Equatable, Sendable {
    var repos: [RepoInfo]
    /// All your repos, which can be more than were fetched.
    var totalCount: Int
    var fetchedAt: Date
}

extension ChosenRepos {
    static let branchesKey = "chosenRepoBranches"
    /// Keeps the default from watching dozens of repos (each one is a request per refresh).
    static let defaultLimit = 10
    /// At most this many chosen repos have their runs checked per poll; more take turns.
    static let perPoll = 10

    /// This poll's turn: `limit` repos from `offset` on, wrapping around, and where the next turn starts.
    static func rotation<T>(_ items: [T], offset: Int, limit: Int = perPoll) -> (turn: [T], next: Int) {
        guard items.count > limit, limit > 0 else { return (items, 0) }
        let start = offset % items.count
        let turn = (0..<limit).map { items[(start + $0) % items.count] }
        return (turn, (start + limit) % items.count)
    }

    /// Until you pick: repos pushed to in the last 30 days that have workflows, most recent first.
    static func defaultChoice(_ repos: [RepoInfo], now: Date) -> [String] {
        let cutoff = now.addingTimeInterval(-30 * 86_400)
        return repos
            .filter { $0.hasWorkflows && ($0.pushedAt ?? .distantPast) >= cutoff }
            .sorted { ($0.pushedAt ?? .distantPast) > ($1.pushedAt ?? .distantPast) }
            .prefix(defaultLimit)
            .map(\.nameWithOwner)
    }

    /// nil until the user has edited the list.
    static func saved(in store: UserDefaults = .standard) -> [String]? {
        store.object(forKey: key) == nil ? nil : load(from: store)
    }

    static func savedBranches(in store: UserDefaults = .standard) -> [String: String] {
        store.dictionary(forKey: branchesKey) as? [String: String] ?? [:]
    }

    static func save(_ repos: [String], branches: [String: String], to store: UserDefaults = .standard) {
        store.set(repos, forKey: key)
        store.set(branches, forKey: branchesKey)
    }

    /// "acme/api, acme/web, mona/contribbar".
    static func list(_ repos: [String]) -> String {
        repos.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.joined(separator: ", ")
    }
}

/// "12m ago", "5h ago", "3d ago", "2w ago", "4mo ago", "2y ago": compact, for the repo picker.
enum CompactAge {
    /// The widest output with digits set monospaced: months run up to 12, years stay at two digits.
    static let widest = "12mo ago"

    static func string(from date: Date, now: Date = .now) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        let day = 86_400.0
        switch seconds {
        case ..<60: return "just now"
        case ..<3600: return "\(Int(seconds / 60))m ago"
        case ..<day: return "\(Int(seconds / 3600))h ago"
        case ..<(7 * day): return "\(Int(seconds / day))d ago"
        case ..<(30 * day): return "\(Int(seconds / (7 * day)))w ago"
        case ..<(365 * day): return "\(Int(seconds / (30 * day)))mo ago"
        default: return "\(Int(seconds / (365 * day)))y ago"
        }
    }
}

extension CIRun {
    /// The same run, kept from an earlier poll.
    var asStale: CIRun {
        var run = self
        run.isStale = true
        return run
    }
}
