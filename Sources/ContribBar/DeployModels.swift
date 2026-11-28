import Foundation

// MARK: - Deployments

/// One deployment, from the Deploys GraphQL query.
struct Deployment: Hashable, Sendable {
    enum State: Hashable, Sendable {
        case deployed, inProgress, queued, waiting, failed, inactive
    }

    let environment: String
    let sha: String
    let createdAt: Date
    /// Who (or which app) created it.
    let creator: String?
    let state: State
    /// When its latest status was posted: when it went live, started or failed.
    let statusAt: Date?
    let logURL: URL?

    /// GraphQL `DeploymentState` plus its latest `DeploymentStatusState` → state. The status is the more precise
    /// of the two (a deployment's own state stays `PENDING` until something posts a status); `ACTIVE` means live.
    static func state(deployment: String?, status: String?) -> State {
        if deployment == "ACTIVE" { return .deployed }
        switch status ?? deployment {
        case "SUCCESS", "ACTIVE": return .deployed
        case "IN_PROGRESS": return .inProgress
        case "QUEUED", "PENDING": return .queued
        case "WAITING": return .waiting
        case "FAILURE", "ERROR": return .failed
        default: return .inactive  // INACTIVE, ABANDONED, DESTROYED
        }
    }

    /// Each environment's most recent deployment. (The query asks for newest first; this doesn't rely on it.)
    static func latestPerEnvironment(_ deployments: [Deployment]) -> [Deployment] {
        var latest: [String: Deployment] = [:]
        for deployment in deployments where latest[deployment.environment].map({ deployment.createdAt > $0.createdAt }) ?? true {
            latest[deployment.environment] = deployment
        }
        return latest.values.sorted { $0.environment < $1.environment }
    }

    /// The Actions run behind it, when its log is one: `…/actions/runs/123/job/456` → 123.
    var runID: Int? { Self.runID(from: logURL) }

    static func runID(from url: URL?) -> Int? {
        guard let parts = url?.pathComponents, let index = parts.firstIndex(of: "runs"), index > 0,
              parts[index - 1] == "actions", index + 1 < parts.count else { return nil }
        return Int(parts[index + 1])
    }

    /// `.github/workflows/release.yml` (or `…@refs/heads/main` for a reusable one) → `release.yml`.
    static func workflowFile(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        let file = path.split(separator: "@").first.map(String.init) ?? path
        return file.split(separator: "/").last.map(String.init)
    }
}

/// An environment holding a waiting Actions run for review, from `pending_deployments`.
struct PendingApproval: Hashable, Sendable {
    let environment: String
    let runID: Int
    let runURL: URL
    let sha: String
    let workflowFile: String?
    /// When the run started waiting (its last update).
    let since: Date
    /// `current_user_can_approve`: you're one of its reviewers.
    let canApprove: Bool
    /// Who can approve it: "@lena", "acme/ops".
    var reviewers: [String] = []
}

// MARK: - Environments

/// One row of the Deploys tab: an environment's latest deployment, plus whatever explains its state.
struct DeployEnvironment: Identifiable, Hashable, Sendable {
    enum Phase: Hashable, Sendable {
        case waitingForYou, waitingForApproval, inProgress, queued, deployed, failed, inactive
    }

    let repository: String
    let name: String
    var deployment: Deployment?
    var approval: PendingApproval?
    /// Commits the default branch has that the deployed one doesn't: 0 is up to date, nil unknown.
    var aheadBy: Int?
    /// The Actions run of an in-progress deploy, with its jobs and typical duration.
    var run: CIRun?
    var workflowFile: String?
    /// Kept from an earlier poll because its repo's deployments didn't load this time.
    var isStale = false

    var id: String { "\(repository)|\(name)" }

    /// The approval, unless the deployment it held has moved on since (approved, then started or finished).
    var activeApproval: PendingApproval? {
        guard let approval else { return nil }
        if let deployment, deployment.sha == approval.sha,
           [.inProgress, .deployed, .failed, .inactive].contains(deployment.state) { return nil }
        return approval
    }

    var phase: Phase {
        if let approval = activeApproval { return approval.canApprove ? .waitingForYou : .waitingForApproval }
        return switch deployment?.state {
        case .inProgress: .inProgress
        case .queued: .queued
        case .waiting: .waitingForApproval
        case .failed: .failed
        case .deployed: .deployed
        case .inactive, nil: .inactive
        }
    }

    var sha: String? { activeApproval?.sha ?? deployment?.sha }

    /// When the deploy started: its run's start, else when it went in progress.
    var startedAt: Date? { run?.startedAt ?? deployment.map { $0.statusAt ?? $0.createdAt } }

    /// When the approval wait began: the held deployment's creation, else the run's last update.
    var waitingSince: Date? {
        guard let approval = activeApproval else { return deployment?.createdAt }
        if let deployment, deployment.sha == approval.sha, deployment.state == .waiting { return min(deployment.createdAt, approval.since) }
        return approval.since
    }

    /// In progress and started in the last few hours: counts toward the countdown and fast polling.
    /// Waiting for an approval never does: nothing is moving until someone acts.
    func isLive(now: Date) -> Bool {
        guard phase == .inProgress, let startedAt else { return false }
        return now.timeIntervalSince(startedAt) < PRCheck.staleAfter
    }

    /// Live, or queued in the last half hour (it should start any moment), as for CI runs.
    func keepsPollingFast(now: Date) -> Bool {
        if isStale { return false }
        if isLive(now: now) { return true }
        guard phase == .queued, let deployment else { return false }
        return now.timeIntervalSince(deployment.createdAt) < 30 * 60
    }

    /// Where a click goes: the approval's run, the deploy's run or log, else the repo's deployments page.
    var url: URL {
        activeApproval?.runURL ?? run?.url ?? deployment?.logURL.flatMap { WebLink.isSafe($0) ? $0 : nil }
            ?? URL(string: "https://github.com/\(repository)/deployments")!
    }

    /// production › staging › preview › everything else.
    static func nameRank(_ name: String) -> Int {
        let name = name.lowercased()
        if name.hasPrefix("prod") { return 0 }
        if name.hasPrefix("stag") { return 1 }
        if name.hasPrefix("preview") { return 2 }
        return 3
    }

    /// Waiting for you first, then in progress, then production, staging, preview, then the rest alphabetically.
    static func sorted(_ environments: [DeployEnvironment]) -> [DeployEnvironment] {
        func urgency(_ environment: DeployEnvironment) -> Int {
            switch environment.phase {
            case .waitingForYou: 0
            case .inProgress: 1
            default: 2
            }
        }
        return environments.sorted { a, b in
            (urgency(a), nameRank(a.name)) != (urgency(b), nameRank(b.name))
                ? (urgency(a), nameRank(a.name)) < (urgency(b), nameRank(b.name))
                : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// What deploys add to the menu bar's countdown: live deploys, plus live CI runs that aren't one of them
    /// (a deploy's run shows up in CI too, and must count once, as the deploy).
    static func inFlight(ciRuns: [CIRun], environments: [DeployEnvironment], now: Date) -> [WorkMenuBarState.InFlight] {
        // Data kept from an earlier poll may long be over: it doesn't count.
        let deploys = environments.filter { !$0.isStale && $0.isLive(now: now) }
        let deployRuns = Set(deploys.compactMap { $0.run?.id ?? $0.deployment?.runID })
        let ci = ciRuns.filter { !$0.isStale && $0.isLive(now: now) && !deployRuns.contains($0.id) }
            .map { WorkMenuBarState.InFlight(kind: .ci, startedAt: $0.startedAt, typical: $0.typical) }
        let deploying = deploys.compactMap { environment in
            environment.startedAt.map {
                WorkMenuBarState.InFlight(kind: .deploy, startedAt: $0, typical: environment.run?.typical,
                                          environment: environment.name)
            }
        }
        return ci + deploying
    }
}

/// One repo's environments, with where its default branch is.
struct DeployRepo: Identifiable, Hashable, Sendable {
    let repository: String
    var defaultBranch: String?
    var headSHA: String?
    var environments: [DeployEnvironment]
    /// Its pending approvals have never loaded this session, so "none waiting" is a guess.
    var approvalsIncomplete = false

    var id: String { repository }
}

// MARK: - The Deploys tab

/// What the Deploys tab shows, from every watched repo's environments.
struct DeploySummary: Equatable, Sendable {
    /// Repos alphabetically, each with its environments in display order.
    var repos: [DeployRepo] = []
    var waitingForYou = 0
    var inProgress = 0

    var environmentCount: Int { repos.reduce(0) { $0 + $1.environments.count } }

    /// `repository` narrows it to one repo (the tab's repo menu); nil is all repos.
    static func make(_ repos: [DeployRepo], repository: String? = nil) -> DeploySummary {
        let shown = repos
            .filter { repository == nil || $0.repository == repository }
            .filter { !$0.environments.isEmpty }
            .sorted { $0.repository.localizedStandardCompare($1.repository) == .orderedAscending }
            .map { repo in
                var repo = repo
                repo.environments = DeployEnvironment.sorted(repo.environments)
                return repo
            }
        let all = shown.flatMap(\.environments)
        return DeploySummary(
            repos: shown,
            waitingForYou: all.count { $0.phase == .waitingForYou },
            inProgress: all.count { $0.phase == .inProgress }
        )
    }

    /// Header subtitle: "1 deploy waiting for your approval · 1 in progress", else "3 environments in 2 repos".
    var subtitle: String {
        var parts: [String] = []
        if waitingForYou > 0 {
            parts.append(waitingForYou == 1 ? "1 deploy waiting for your approval" : "\(waitingForYou) deploys waiting for your approval")
        }
        if inProgress > 0 {
            parts.append(parts.isEmpty ? (inProgress == 1 ? "1 deploy in progress" : "\(inProgress) deploys in progress")
                                       : "\(inProgress) in progress")
        }
        if !parts.isEmpty { return parts.joined(separator: " · ") }
        let environments = environmentCount == 1 ? "1 environment" : "\(environmentCount) environments"
        return repos.count == 1 ? "\(environments) in 1 repo" : "\(environments) in \(repos.count) repos"
    }

    /// Repos in the tab's repo menu, alphabetically.
    static func repositories(_ repos: [DeployRepo]) -> [String] {
        repos.filter { !$0.environments.isEmpty }.map(\.repository)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

/// The drift column: one filled dot for the deployed commit, then a hollow dot per commit the branch is ahead.
enum DeployDrift {
    static let maxDots = 6

    static func hollowDots(_ aheadBy: Int) -> Int { min(max(aheadBy, 0), maxDots) }

    /// More commits than dots: a "+" follows them.
    static func overflows(_ aheadBy: Int) -> Bool { aheadBy > maxDots }

    /// "main is 6 commits ahead", "Up to date with main".
    static func text(_ aheadBy: Int, branch: String) -> String {
        switch aheadBy {
        case ...0: "Up to date with \(branch)"
        case 1: "\(branch) is 1 commit ahead"
        default: "\(branch) is \(aheadBy) commits ahead"
        }
    }
}

/// Identifies one drift lookup: it only changes when the deployed commit or the branch head does.
struct DriftKey: Hashable, Sendable {
    let repository: String
    let base: String
    let head: String
}
