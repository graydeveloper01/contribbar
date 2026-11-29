import Foundation

// MARK: - Settings

/// Settings › "Notify me when", remembered in UserDefaults.
struct NotificationSettings: Codable, Equatable, Sendable {
    static let key = "notifications"
    static let defaults = NotificationSettings()

    var ciFailed = true
    var deployApproval = true
    var readyToMerge = true
    var reviewRequested = true
    var changesRequested = true
    var deployFinished = false

    var anyOn: Bool { ciFailed || deployApproval || readyToMerge || reviewRequested || changesRequested || deployFinished }

    func isOn(_ kind: NotificationEvents.Kind) -> Bool {
        switch kind {
        case .ciFailed: ciFailed
        case .readyToMerge: readyToMerge
        case .changesRequested: changesRequested
        case .reviewRequested: reviewRequested
        case .deployApproval: deployApproval
        case .deployFinished: deployFinished
        }
    }

    static func load(from store: UserDefaults = .standard) -> NotificationSettings {
        store.data(forKey: key).flatMap { try? JSONDecoder().decode(NotificationSettings.self, from: $0) } ?? .defaults
    }

    func save(to store: UserDefaults = .standard) {
        if self == .defaults {
            store.removeObject(forKey: Self.key)
        } else if let data = try? JSONEncoder().encode(self) {
            store.set(data, forKey: Self.key)
        }
    }

    // Missing keys (from an older version) fall back to the defaults instead of failing the whole decode.
    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = NotificationSettings.defaults
        ciFailed = try c.decodeIfPresent(Bool.self, forKey: .ciFailed) ?? d.ciFailed
        deployApproval = try c.decodeIfPresent(Bool.self, forKey: .deployApproval) ?? d.deployApproval
        readyToMerge = try c.decodeIfPresent(Bool.self, forKey: .readyToMerge) ?? d.readyToMerge
        reviewRequested = try c.decodeIfPresent(Bool.self, forKey: .reviewRequested) ?? d.reviewRequested
        changesRequested = try c.decodeIfPresent(Bool.self, forKey: .changesRequested) ?? d.changesRequested
        deployFinished = try c.decodeIfPresent(Bool.self, forKey: .deployFinished) ?? d.deployFinished
    }
}

// MARK: - Snapshot

/// What notifications compare between two polls: only the parts that can turn into one.
struct WorkSnapshot: Equatable, Sendable {
    struct PR: Equatable, Sendable {
        let id: URL
        let repository: String
        let number: Int
        let title: String
        let headSHA: String?
        let ci: CIStatus
        let chip: ReviewChip?
        let reviewDecision: ReviewDecision?
        let failedChecks: Int
        let checkCount: Int
        /// The failed run's job and step, when its jobs were loaded.
        var failedJob: String?
        var failedStep: String?
        /// Where a CI failure banner goes: the failed job, else the run, else the PR's checks.
        var failureURL: URL?
        /// The first failing check's name, when there's no job to name.
        var firstFailedCheck: String?
        /// The failed run and its attempt ("123/2"), so a re-run that fails again is news.
        var failedRun: String?
        /// GitHub computes it lazily, so UNKNOWN comes and goes; the tracker carries the last known value over it.
        var mergeable: Mergeable = .unknown
        /// Its checks never loaded: a change from here is the first look, not a transition.
        var checksIncomplete = false

        /// Whether it was ready to merge; nil while its mergeability is unknown (no information).
        var isReadyToMerge: Bool? {
            guard mergeable != .unknown else { return nil }
            return ReviewChip.of(isDraft: chip == .draft, decision: reviewDecision, mergeable: mergeable, ci: ci) == .readyToMerge
        }
    }

    struct ReviewRequest: Equatable, Sendable {
        let id: URL
        let repository: String
        let number: Int
        let title: String
        let author: String?
        let requestedAt: Date?
        /// Requested from one of your teams, not from you by name.
        let viaTeam: Bool
    }

    struct Environment: Equatable, Sendable {
        let repository: String
        let name: String
        /// The latest deployment's identity (commit and creation time) and state.
        let deploymentKey: String?
        let state: Deployment.State?
        let sha: String?
        /// The run holding it for your approval (only approvals you can give).
        let approvalRunID: Int?
        let approvalSHA: String?
        let workflowFile: String?
        let url: URL

        var id: String { "\(repository)|\(name)" }
    }

    var yours: [PR] = []
    var reviewRequests: [ReviewRequest] = []
    /// Per watched repo; nil until deploys have loaded once.
    var deploys: [String: [Environment]]?
    /// Repos whose pending approvals never loaded: "none waiting" there is a guess.
    var incompleteApprovals: Set<String> = []
    /// When the poll was made.
    var takenAt: Date?
    /// Items kept from earlier polls that were missing from this one, by `carryKey`: how many polls in a row.
    var missedPolls: [String: Int] = [:]

    /// Builds one from the store's state. `yours` is what the Pull Requests tab shows (so its filters apply);
    /// review requests come from the raw lists, so turning the team filter on doesn't make them all look new.
    static func make(yours: [PullRequest], lists: PullRequestLists, ciRuns: [CIRun]?, deployRepos: [DeployRepo]?,
                     takenAt: Date? = nil) -> WorkSnapshot {
        let prs = yours.map { pr in
            var item = PR(id: pr.id, repository: pr.repository, number: pr.number, title: pr.title, headSHA: pr.headSHA,
                          ci: pr.ci, chip: pr.chip, reviewDecision: pr.reviewDecision, failedChecks: pr.failedChecks.count,
                          checkCount: pr.checkCount)
            item.mergeable = pr.mergeable
            item.checksIncomplete = pr.checksIncomplete
            item.firstFailedCheck = pr.failedChecks.first?.name
            item.failureURL = pr.failingLogURL
            // The newest failed run on this PR, preferring its current commit.
            let failed = (ciRuns ?? [])
                .filter { $0.repository == pr.repository && $0.pullRequest == pr.number && $0.isFailure }
                .sorted { ($0.headSHA == pr.headSHA ? 1 : 0, $0.updatedAt) > ($1.headSHA == pr.headSHA ? 1 : 0, $1.updatedAt) }
                .first
            if let failed {
                item.failedRun = "\(failed.id)/\(failed.attempt)"
                item.failedJob = failed.jobs?.jobName
                item.failedStep = failed.jobs?.stepName
                item.failureURL = failed.jobs?.logURL ?? failed.url
            }
            return item
        }

        let direct = Set(lists.directReviewRequests.map(\.id))
        var seen = Set<URL>()
        let requests = (lists.directReviewRequests + lists.allReviewRequests)
            .filter { seen.insert($0.id).inserted }
            .map { pr in
                ReviewRequest(id: pr.id, repository: pr.repository, number: pr.number, title: pr.title, author: pr.author,
                              requestedAt: pr.reviewRequestedAt, viaTeam: !direct.contains(pr.id))
            }

        let deploys = deployRepos.map { repos in
            Dictionary(repos.map { repo in
                (repo.repository, repo.environments.map { environment in
                    let approval = environment.phase == .waitingForYou ? environment.activeApproval : nil
                    return Environment(
                        repository: repo.repository, name: environment.name,
                        deploymentKey: environment.deployment.map { "\($0.sha)@\(Int($0.createdAt.timeIntervalSince1970))" },
                        state: environment.deployment?.state, sha: environment.deployment?.sha,
                        approvalRunID: approval?.runID, approvalSHA: approval?.sha,
                        workflowFile: approval?.workflowFile ?? environment.workflowFile, url: environment.url
                    )
                })
            }, uniquingKeysWith: { a, _ in a })
        }
        let incomplete = Set((deployRepos ?? []).filter(\.approvalsIncomplete).map(\.repository))
        return WorkSnapshot(yours: prs, reviewRequests: requests, deploys: deploys, incompleteApprovals: incomplete, takenAt: takenAt)
    }

    /// Mergeability GitHub hasn't computed (yet, or again after a push to the base branch) keeps its last known value.
    func carryingKnownMergeable(from old: WorkSnapshot) -> WorkSnapshot {
        let known = Dictionary(old.yours.filter { $0.mergeable != .unknown }.map { ($0.id, $0.mergeable) },
                               uniquingKeysWith: { a, _ in a })
        var carried = self
        for index in carried.yours.indices where carried.yours[index].mergeable == .unknown {
            if let value = known[carried.yours[index].id] { carried.yours[index].mergeable = value }
        }
        return carried
    }

    /// After a poll with errors, items it couldn't load may be missing. Keeping their previous version means
    /// that when they come back next time, they're not mistaken for new ones. Only for `maxMissedPolls` partial
    /// polls in a row, though: when every poll has errors (an org whose SAML session keeps failing), whatever was
    /// really closed, merged or reviewed must still age out, or a later request for it would never be news.
    func keepingMissing(from old: WorkSnapshot, maxMissedPolls: Int = WorkSnapshot.maxMissedPolls) -> WorkSnapshot {
        var merged = self
        merged.missedPolls = [:]
        func keep(_ key: String) -> Bool {
            let missed = (old.missedPolls[key] ?? 0) + 1
            guard missed <= maxMissedPolls else { return false }
            merged.missedPolls[key] = missed
            return true
        }
        let prs = Set(yours.map(\.id))
        merged.yours += old.yours.filter { !prs.contains($0.id) && keep(Self.carryKey(pr: $0.id)) }
        let requests = Set(reviewRequests.map(\.id))
        merged.reviewRequests += old.reviewRequests.filter { !requests.contains($0.id) && keep(Self.carryKey(request: $0.id)) }
        if let oldDeploys = old.deploys {
            var deploys = merged.deploys ?? [:]
            for (repo, environments) in oldDeploys {
                let current = deploys[repo] ?? []
                let names = Set(current.map(\.name))
                let kept = environments.filter { !names.contains($0.name) && keep(Self.carryKey(environment: $0.id)) }
                if deploys[repo] != nil || !kept.isEmpty { deploys[repo] = current + kept }
            }
            merged.deploys = deploys
        }
        return merged
    }

    /// Two partial polls in a row: enough to bridge a passing error without keeping what's gone for long.
    static let maxMissedPolls = 2

    static func carryKey(pr id: URL) -> String { "pr:\(id.absoluteString)" }
    static func carryKey(request id: URL) -> String { "request:\(id.absoluteString)" }
    static func carryKey(environment id: String) -> String { "deploy:\(id)" }
}

// MARK: - Events

/// Which changes between two polls deserve a notification. Pure, so it's tested.
enum NotificationEvents {
    enum Kind: String, CaseIterable, Sendable {
        case ciFailed, readyToMerge, changesRequested, reviewRequested, deployApproval, deployFinished
    }

    struct Event: Equatable, Sendable {
        let kind: Kind
        /// Stable per event, so a repeat replaces the earlier banner (and is never sent twice).
        let id: String
        let title: String
        let body: String
        /// What a click opens: the PR, the run, or the run waiting for approval.
        let url: URL
    }

    /// - Parameter includeTeamRequests: the PR filter "Requested from my teams" is on.
    static func diff(old: WorkSnapshot, new: WorkSnapshot, settings: NotificationSettings,
                     includeTeamRequests: Bool = false) -> [Event] {
        var events: [Event] = []

        // Your PRs: only changes to ones already seen. A PR that just appeared (newly opened, or shown again by
        // a filter) is a baseline, not a transition. So are checks that hadn't loaded before.
        let before = Dictionary(old.yours.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for pr in new.yours {
            guard let previous = before[pr.id] else { continue }
            let sha = pr.headSHA ?? "-"
            let checksKnown = !previous.checksIncomplete && !pr.checksIncomplete
            if checksKnown && pr.ci == .failed && previous.ci != .failed {
                let run = pr.failedRun.map { ":\($0)" } ?? ""
                events.append(Event(kind: .ciFailed, id: "ci-failed:\(pr.repository)#\(pr.number):\(sha)\(run)",
                                    title: "CI failed · \(shortName(pr.repository)) #\(pr.number)",
                                    body: ciFailureBody(pr), url: pr.failureURL ?? pr.id))
            }
            // Only from a known "not ready": mergeability GitHub hadn't computed yet says nothing about before.
            if checksKnown && pr.chip == .readyToMerge && previous.isReadyToMerge == false {
                let body = switch pr.checkCount {
                case 0: "It's approved and has no conflicts."
                case 1: "Its check passed and it's approved."
                default: "All \(pr.checkCount) checks passed and it's approved."
                }
                events.append(Event(kind: .readyToMerge, id: "ready:\(pr.repository)#\(pr.number):\(sha)",
                                    title: "Ready to merge · \(shortName(pr.repository)) #\(pr.number)", body: body, url: pr.id))
            }
            if pr.reviewDecision == .changesRequested && previous.reviewDecision != .changesRequested {
                events.append(Event(kind: .changesRequested, id: "changes:\(pr.repository)#\(pr.number):\(sha)",
                                    title: "Changes requested · \(shortName(pr.repository)) #\(pr.number)",
                                    body: "A reviewer asked for changes to “\(pr.title)”.", url: pr.id))
            }
        }

        // Review requests: new in your queue, or newly visible (requested by name after only through a team).
        // One requested well before the last poll was only missing from it (search results come and go): not new.
        func visible(_ request: WorkSnapshot.ReviewRequest) -> Bool { !request.viaTeam || includeTeamRequests }
        let requestedBefore = Dictionary(old.reviewRequests.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let cutoff = old.takenAt?.addingTimeInterval(-reentryGrace)
        for request in new.reviewRequests where visible(request) {
            if let previous = requestedBefore[request.id], visible(previous) {
                // Already in the queue. Unless it was only kept from before a poll with errors and has been
                // requested again since (reviewed, then re-requested while that poll couldn't see it).
                guard old.missedPolls[WorkSnapshot.carryKey(request: request.id)] != nil,
                      let at = request.requestedAt, let before = previous.requestedAt, at > before else { continue }
            }
            if let cutoff, let at = request.requestedAt, at < cutoff { continue }
            let who = request.author.map { "@\($0)" } ?? "Someone"
            let whom = request.viaTeam ? "your team" : "you"
            let stamp = request.requestedAt.map { String(Int($0.timeIntervalSince1970)) } ?? "-"
            events.append(Event(kind: .reviewRequested, id: "review:\(request.repository)#\(request.number):\(stamp)",
                                title: "Review requested · \(shortName(request.repository)) #\(request.number)",
                                body: "\(who) asked \(whom) to review “\(request.title)”.", url: request.id))
        }

        // Deploys: only in repos that were already watched, so choosing a repo doesn't announce its state.
        if let oldDeploys = old.deploys, let newDeploys = new.deploys {
            for repo in newDeploys.keys.sorted() {
                guard let previous = oldDeploys[repo] else { continue }
                let byName = Dictionary(previous.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
                let approvalsBefore = Set(previous.compactMap(\.approvalRunID))
                let approvalsKnown = !old.incompleteApprovals.contains(repo)
                for environment in newDeploys[repo] ?? [] {
                    if approvalsKnown, let runID = environment.approvalRunID, !approvalsBefore.contains(runID) {
                        let via = environment.workflowFile ?? "A workflow"
                        let sha = (environment.approvalSHA ?? environment.sha).map { " \(String($0.prefix(7)))" } ?? ""
                        events.append(Event(kind: .deployApproval, id: "deploy-approval:\(repo)/\(environment.name):\(runID)",
                                            title: "Deploy waiting for you · \(repo)",
                                            body: "\(via) wants to deploy\(sha) to \(environment.name).", url: environment.url))
                    }
                    if let event = deployFinished(environment, before: byName[environment.name]) { events.append(event) }
                }
            }
        }
        return events.filter { settings.isOn($0.kind) }
    }

    private static let finished: Set<Deployment.State> = [.deployed, .failed]

    /// Search results lag a little behind a new request, so one made just before the last poll can first show
    /// up in this one.
    static let reentryGrace: TimeInterval = 10 * 60

    /// A deployment that went live or failed since the last poll: one that was running, or a new one
    /// that started and finished in between.
    private static func deployFinished(_ environment: WorkSnapshot.Environment, before: WorkSnapshot.Environment?) -> Event? {
        guard let state = environment.state, finished.contains(state), let key = environment.deploymentKey,
              let before, before.deploymentKey != nil else { return nil }
        let changed = before.deploymentKey != key || !(before.state.map(finished.contains) ?? false)
        guard changed else { return nil }
        let sha = environment.sha.map { String($0.prefix(7)) } ?? "The new version"
        let repo = environment.repository
        return state == .deployed
            ? Event(kind: .deployFinished, id: "deploy-done:\(repo)/\(environment.name):\(key)",
                    title: "Deployed · \(repo)", body: "\(sha) is live on \(environment.name).", url: environment.url)
            : Event(kind: .deployFinished, id: "deploy-done:\(repo)/\(environment.name):\(key)",
                    title: "Deploy failed · \(repo)", body: "\(sha) failed to deploy to \(environment.name).", url: environment.url)
    }

    /// "test (macos-26) failed in GitHubClientTests. 2 of 9 checks failed."
    static func ciFailureBody(_ pr: WorkSnapshot.PR) -> String {
        var parts: [String] = []
        if let job = pr.failedJob {
            parts.append(pr.failedStep.map { "\(job) failed in \($0)." } ?? "\(job) failed.")
        } else if let check = pr.firstFailedCheck {
            parts.append("\(check) failed.")
        }
        if pr.failedChecks > 0 {
            let total = max(pr.checkCount, pr.failedChecks)
            parts.append("\(pr.failedChecks) of \(total) \(total == 1 ? "check" : "checks") failed.")
        }
        return parts.isEmpty ? "Checks failed on “\(pr.title)”." : parts.joined(separator: " ")
    }

    /// "mona/contribbar" → "contribbar".
    static func shortName(_ repository: String) -> String {
        repository.split(separator: "/").last.map(String.init) ?? repository
    }
}

// MARK: - Tracking

/// The previous poll and what's been sent, so each change is announced once.
struct NotificationTracker: Sendable {
    /// nil until the next successful poll, which only sets it: at launch, after an account change,
    /// and when Work becomes ready again.
    private(set) var baseline: WorkSnapshot?
    private var sent: [String] = []
    private var sentSet: Set<String> = []
    /// Identifiers remembered; older ones are forgotten first.
    static let memory = 500

    /// The next poll sets a new baseline. What's been sent is kept, so nothing is sent twice.
    mutating func reset() { baseline = nil }

    /// - Parameter partial: the poll had errors, so missing items may only be missing this time.
    mutating func update(_ snapshot: WorkSnapshot, partial: Bool, settings: NotificationSettings,
                         includeTeamRequests: Bool) -> [NotificationEvents.Event] {
        let old = baseline
        let snapshot = old.map { snapshot.carryingKnownMergeable(from: $0) } ?? snapshot
        baseline = partial ? old.map { snapshot.keepingMissing(from: $0) } ?? snapshot : snapshot
        guard let old else { return [] }
        let events = NotificationEvents.diff(old: old, new: snapshot, settings: settings, includeTeamRequests: includeTeamRequests)
            .filter { !sentSet.contains($0.id) }
        for event in events where sentSet.insert(event.id).inserted { sent.append(event.id) }
        if sent.count > Self.memory {
            for id in sent.prefix(sent.count - Self.memory) { sentSet.remove(id) }
            sent.removeFirst(sent.count - Self.memory)
        }
        return events
    }
}
