import Foundation
import Testing
@testable import ContribBar

// Regressions from the final review: false or missed notifications, polling on kept data, rate limits,
// request volume, deploys in busy repos, the response cache, and links.

private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
private let prURL = URL(string: "https://github.com/acme/api/pull/1")!

private func pull(mergeable: Mergeable, checks: [PRCheck], decision: ReviewDecision = .approved) -> PullRequest {
    PullRequest(number: 1, title: "t", url: prURL, isDraft: false, createdAt: now, updatedAt: now, repository: "acme/api",
                author: "mona", reviewDecision: decision, mergeable: mergeable, additions: 1, deletions: 1,
                checks: checks, checkCount: checks.count, rollupState: nil, reviewRequestedAt: nil, headSHA: "abc", headRefName: "b")
}

private let passed = [PRCheck(name: "ci", state: .passed, url: nil, startedAt: now, completedAt: now)]
private let running = [PRCheck(name: "ci", state: .running, url: nil, startedAt: now, completedAt: nil, isInProgress: true)]

private func snap(_ prs: [PullRequest], deploys: [DeployRepo]? = nil, runs: [CIRun]? = nil, at: Date? = nil) -> WorkSnapshot {
    WorkSnapshot.make(yours: prs, lists: .init(), ciRuns: runs, deployRepos: deploys, takenAt: at)
}

private extension NotificationTracker {
    mutating func kinds(_ snapshot: WorkSnapshot, partial: Bool = false) -> [NotificationEvents.Kind] {
        update(snapshot, partial: partial, settings: .defaults, includeTeamRequests: false).map(\.kind)
    }
}

@Suite struct ReadyToMergeTests {
    // GitHub computes mergeability lazily: an approved, green PR first comes back UNKNOWN ("Approved"), then MERGEABLE.
    @Test func unknownMergeabilityAtLaunchIsNotATransition() {
        var tracker = NotificationTracker()
        #expect(tracker.kinds(snap([pull(mergeable: .unknown, checks: passed)])).isEmpty)
        #expect(tracker.kinds(snap([pull(mergeable: .mergeable, checks: passed)])).isEmpty)
    }

    @Test func basePushResettingMergeabilityIsNotATransition() {
        var tracker = NotificationTracker()
        _ = tracker.kinds(snap([pull(mergeable: .mergeable, checks: passed)]))
        #expect(tracker.kinds(snap([pull(mergeable: .unknown, checks: passed)])).isEmpty)
        #expect(tracker.kinds(snap([pull(mergeable: .mergeable, checks: passed)])).isEmpty)
    }

    @Test func checksPassingIsStillNews() {
        var tracker = NotificationTracker()
        _ = tracker.kinds(snap([pull(mergeable: .mergeable, checks: running)]))
        // Mergeability recomputed after a push meanwhile: the last known value stands in.
        _ = tracker.kinds(snap([pull(mergeable: .unknown, checks: running)]))
        #expect(tracker.kinds(snap([pull(mergeable: .mergeable, checks: passed)])) == [.readyToMerge])
    }

    @Test func conflictsResolvedIsNews() {
        var tracker = NotificationTracker()
        _ = tracker.kinds(snap([pull(mergeable: .conflicting, checks: passed)]))
        #expect(tracker.kinds(snap([pull(mergeable: .mergeable, checks: passed)])) == [.readyToMerge])
    }
}

@Suite struct IncompleteBaselineTests {
    private func environment(approved: Bool) -> DeployEnvironment {
        let deployment = Deployment(environment: "production", sha: "abc", createdAt: now, creator: "mona", state: .waiting,
                                    statusAt: nil, logURL: nil)
        var environment = DeployEnvironment(repository: "acme/web", name: "production", deployment: deployment)
        if approved {
            environment.approval = PendingApproval(environment: "production", runID: 9, runURL: prURL, sha: "abc",
                                                   workflowFile: "r.yml", since: now, canApprove: true)
        }
        return environment
    }

    // First poll: the repo's approvals failed, so "none waiting" was a guess. Once they load, the approval isn't new.
    @Test func approvalsThatNeverLoadedAreNotABaseline() {
        var tracker = NotificationTracker()
        let guessed = DeployRepo(repository: "acme/web", environments: [environment(approved: false)], approvalsIncomplete: true)
        let loaded = DeployRepo(repository: "acme/web", environments: [environment(approved: true)])
        _ = tracker.kinds(snap([], deploys: [guessed]), partial: true)
        #expect(tracker.kinds(snap([], deploys: [loaded])).isEmpty)
    }

    // Approvals that loaded once and then failed are the last known state: what's new after them is news.
    @Test func approvalsKeptFromAnEarlierLoadStillCount() {
        var tracker = NotificationTracker()
        let none = DeployRepo(repository: "acme/web", environments: [environment(approved: false)])
        _ = tracker.kinds(snap([], deploys: [none]))
        _ = tracker.kinds(snap([], deploys: [none]), partial: true)
        let loaded = DeployRepo(repository: "acme/web", environments: [environment(approved: true)])
        #expect(tracker.kinds(snap([], deploys: [loaded])) == [.deployApproval])
    }

    private func node(_ checks: String) -> String {
        """
        {"number": 1, "title": "PR 1", "url": "https://github.com/a/b/pull/1", "isDraft": false,
         "createdAt": "2026-01-01T00:00:00Z", "updatedAt": "2026-01-02T00:00:00Z", "repository": {"nameWithOwner": "a/b"},
         "author": {"login": "mona"}, "reviewDecision": null, "mergeable": "MERGEABLE", "additions": 1, "deletions": 1,
         \(checks)}
        """
    }

    private func body(_ node: String, errors: String = "") -> Data {
        Data("""
        {"data": {"viewer": {"login": "mona"}, "authored": {"nodes": [\(node)]}, "assigned": {"nodes": []},
                  "direct": {"nodes": []}, "requested": {"nodes": []}}
         \(errors.isEmpty ? "" : ", \"errors\": \(errors)")}
        """.utf8)
    }

    private let erroredChecks = #""commits": null"#
    private let checksError = #"[{"message": "timeout", "path": ["authored", "nodes", 0, "commits"]}]"#
    private let failing = #""commits": {"nodes": [{"commit": {"statusCheckRollup": {"state": "FAILURE", "contexts": {"totalCount": 1, "nodes": [{"__typename": "CheckRun", "name": "test", "status": "COMPLETED", "conclusion": "FAILURE"}]}}}}]}"#
    private let green = #""commits": {"nodes": [{"commit": {"statusCheckRollup": {"state": "SUCCESS", "contexts": {"totalCount": 1, "nodes": [{"__typename": "CheckRun", "name": "test", "status": "COMPLETED", "conclusion": "SUCCESS"}]}}}}]}"#

    private func snapshot(_ lists: PullRequestLists) -> WorkSnapshot {
        WorkSnapshot.make(yours: PRSections.make(lists, filters: .defaults, chosenRepos: []).yours, lists: lists,
                          ciRuns: nil, deployRepos: nil)
    }

    // First poll: the PR's checks errored, so "no checks" was made up. Once they load failing, that's not a transition.
    @Test func checksThatNeverLoadedAreNotABaseline() throws {
        var tracker = NotificationTracker()
        let first = try WorkClient.pullRequests(json: body(node(erroredChecks), errors: checksError), includeInvolved: false)
        #expect(first.lists.authored[0].checksIncomplete)
        _ = tracker.kinds(snapshot(first.lists), partial: true)
        let second = try WorkClient.pullRequests(json: body(node(failing)), includeInvolved: false, previous: first.lists)
        #expect(!second.lists.authored[0].checksIncomplete)
        #expect(second.lists.authored[0].ci == .failed)
        #expect(tracker.kinds(snapshot(second.lists)).isEmpty)
    }

    @Test func checksKeptFromAnEarlierLoadStayComplete() throws {
        var tracker = NotificationTracker()
        let first = try WorkClient.pullRequests(json: body(node(green)), includeInvolved: false)
        _ = tracker.kinds(snapshot(first.lists))
        let second = try WorkClient.pullRequests(json: body(node(erroredChecks), errors: checksError), includeInvolved: false,
                                                 previous: first.lists)
        #expect(!second.lists.authored[0].checksIncomplete && second.lists.authored[0].ci == .passed)
        _ = tracker.kinds(snapshot(second.lists), partial: true)
        let third = try WorkClient.pullRequests(json: body(node(failing)), includeInvolved: false, previous: second.lists)
        #expect(tracker.kinds(snapshot(third.lists)) == [.ciFailed])
    }

    // Kept checks still running don't keep polling fast either (see `WorkStore.runningDescription`).
    @Test func incompleteChecksFlagSurvivesFurtherErrors() throws {
        let first = try WorkClient.pullRequests(json: body(node(erroredChecks), errors: checksError), includeInvolved: false)
        let second = try WorkClient.pullRequests(json: body(node(erroredChecks), errors: checksError), includeInvolved: false,
                                                 previous: first.lists)
        #expect(second.lists.authored[0].checksIncomplete)
    }
}

@Suite struct ReviewRequestReentryTests {
    private func request(requestedMinutesAgo minutes: Double) -> WorkSnapshot.ReviewRequest {
        WorkSnapshot.ReviewRequest(id: URL(string: "https://github.com/acme/web/pull/5")!, repository: "acme/web", number: 5,
                                   title: "Fix", author: "lena", requestedAt: now.addingTimeInterval(-minutes * 60), viaTeam: false)
    }

    @Test func searchesAreSortedByUpdate() {
        let query = WorkClient.pullRequestsQuery(includeInvolved: false)
        #expect(query.contains(#"query: "is:open is:pr archived:false review-requested:@me sort:updated-desc""#))
        #expect(query.contains(#"query: "is:open is:pr archived:false user-review-requested:@me sort:updated-desc""#))
    }

    @Test func oldRequestComingBackIsNotNew() {
        let old = WorkSnapshot(takenAt: now.addingTimeInterval(-20))
        // Requested two days ago, missing from the last poll's results: a re-entry.
        let back = WorkSnapshot(reviewRequests: [request(requestedMinutesAgo: 2 * 24 * 60)], takenAt: now)
        #expect(NotificationEvents.diff(old: old, new: back, settings: .defaults).isEmpty)
        // Requested just now: new.
        let fresh = WorkSnapshot(reviewRequests: [request(requestedMinutesAgo: 1)], takenAt: now)
        #expect(NotificationEvents.diff(old: old, new: fresh, settings: .defaults).map(\.kind) == [.reviewRequested])
        // Requested just before the last poll but not in its results yet (search lags a little): still new.
        let lagging = WorkSnapshot(reviewRequests: [request(requestedMinutesAgo: 3)], takenAt: now)
        #expect(NotificationEvents.diff(old: old, new: lagging, settings: .defaults).map(\.kind) == [.reviewRequested])
    }
}

@Suite struct CIFailedRerunTests {
    private func run(attempt: Int, failed: Bool) -> CIRun {
        CIRun(id: 4, attempt: attempt, repository: "acme/api", workflowID: 1, workflowName: "CI", branch: "b", headSHA: "abc",
              state: failed ? .completed(conclusion: "failure") : .running, createdAt: now, startedAt: now, updatedAt: now,
              url: URL(string: "https://github.com/acme/api/actions/runs/4")!, pullRequest: 1)
    }

    private let failedChecks = [PRCheck(name: "ci", state: .failed, url: nil, startedAt: now, completedAt: now)]

    @Test func rerunFailingAgainOnTheSameCommitNotifiesAgain() {
        var tracker = NotificationTracker()
        _ = tracker.kinds(snap([pull(mergeable: .mergeable, checks: running)], runs: [run(attempt: 1, failed: false)]))
        let first = tracker.update(snap([pull(mergeable: .mergeable, checks: failedChecks)], runs: [run(attempt: 1, failed: true)]),
                                   partial: false, settings: .defaults, includeTeamRequests: false)
        #expect(first.map(\.id) == ["ci-failed:acme/api#1:abc:4/1"])
        _ = tracker.kinds(snap([pull(mergeable: .mergeable, checks: running)], runs: [run(attempt: 2, failed: false)]))
        let second = tracker.update(snap([pull(mergeable: .mergeable, checks: failedChecks)], runs: [run(attempt: 2, failed: true)]),
                                    partial: false, settings: .defaults, includeTeamRequests: false)
        #expect(second.map(\.id) == ["ci-failed:acme/api#1:abc:4/2"])
    }
}

@Suite struct StaleDataTests {
    private func liveRun(stale: Bool) -> CIRun {
        var run = CIRun(id: 1, attempt: 1, repository: "a/b", workflowID: 1, workflowName: "CI", branch: "main", headSHA: "abc",
                        state: .running, createdAt: now.addingTimeInterval(-60), startedAt: now.addingTimeInterval(-60),
                        updatedAt: now, url: URL(string: "https://github.com/a/b/actions/runs/1")!, typical: 120)
        run.isStale = stale
        return run
    }

    @Test func keptRunsDontKeepPollingFastOrCountDown() {
        #expect(liveRun(stale: false).keepsPollingFast(now: now))
        #expect(!liveRun(stale: true).keepsPollingFast(now: now))
        #expect(liveRun(stale: false).asStale.isStale)
        #expect(DeployEnvironment.inFlight(ciRuns: [liveRun(stale: true)], environments: [], now: now).isEmpty)
        #expect(DeployEnvironment.inFlight(ciRuns: [liveRun(stale: false)], environments: [], now: now).count == 1)
    }

    @Test func keptDeploysDontEither() {
        let deployment = Deployment(environment: "staging", sha: "abc", createdAt: now.addingTimeInterval(-90), creator: "mona",
                                    state: .inProgress, statusAt: now.addingTimeInterval(-80), logURL: nil)
        var environment = DeployEnvironment(repository: "a/b", name: "staging", deployment: deployment)
        #expect(environment.keepsPollingFast(now: now))
        #expect(DeployEnvironment.inFlight(ciRuns: [], environments: [environment], now: now).count == 1)
        environment.isStale = true
        #expect(!environment.keepsPollingFast(now: now))
        #expect(DeployEnvironment.inFlight(ciRuns: [], environments: [environment], now: now).isEmpty)
    }
}

@Suite struct RateLimitTests {
    private let reset = now.addingTimeInterval(600)
    private var resetHeader: String { String(Int(reset.timeIntervalSince1970)) }

    @Test func primaryLimitWaitsForTheReset() throws {
        let limit = try #require(WorkClient.rateLimit(status: 403, headers: ["x-ratelimit-remaining": "0", "x-ratelimit-reset": resetHeader],
                                                      body: Data(), now: now))
        #expect(limit.until == reset && limit.refused)
    }

    @Test func retryAfterWins() throws {
        let limit = try #require(WorkClient.rateLimit(status: 403, headers: ["retry-after": "90"], body: Data(), now: now))
        #expect(limit.until == now.addingTimeInterval(90) && limit.refused)
    }

    @Test func tooManyRequestsWithoutHeadersWaitsAMinute() throws {
        let limit = try #require(WorkClient.rateLimit(status: 429, headers: [:], body: Data(), now: now))
        #expect(limit.until == now.addingTimeInterval(60))
    }

    @Test func secondaryLimitByItsMessage() throws {
        let body = Data(#"{"message": "You have exceeded a secondary rate limit."}"#.utf8)
        let limit = try #require(WorkClient.rateLimit(status: 403, headers: ["x-ratelimit-remaining": "4000"], body: body, now: now))
        #expect(limit.until == now.addingTimeInterval(60))
    }

    @Test func graphQLRefusesWithA200() throws {
        let body = Data(#"{"errors": [{"type": "RATE_LIMITED", "message": "API rate limit exceeded"}]}"#.utf8)
        let headers = ["x-ratelimit-remaining": "0", "x-ratelimit-reset": resetHeader]
        let limit = try #require(WorkClient.rateLimit(status: 200, headers: headers, body: body, now: now))
        #expect(limit.until == reset && limit.refused)
        // The last allowed request still went through; the next one would be refused.
        let last = try #require(WorkClient.rateLimit(status: 200, headers: headers, body: Data(#"{"data": {}}"#.utf8), now: now))
        #expect(!last.refused)
    }

    @Test func otherErrorsAreNotRateLimits() {
        let saml = Data(#"{"message": "Resource protected by organization SAML enforcement."}"#.utf8)
        #expect(WorkClient.rateLimit(status: 403, headers: ["x-ratelimit-remaining": "4999"], body: saml, now: now) == nil)
        #expect(WorkClient.rateLimit(status: 200, headers: ["x-ratelimit-remaining": "12"], body: Data(), now: now) == nil)
        #expect(WorkClient.rateLimit(status: 502, headers: [:], body: Data(), now: now) == nil)
    }

    @Test func limitsHoldRequestsUntilTheyEnd() {
        let limits = RateLimits()
        #expect(throws: Never.self) { try limits.check(RateLimits.core, now: now) }
        limits.record(reset, resource: RateLimits.core)
        limits.record(now.addingTimeInterval(60), resource: RateLimits.core)  // an earlier end doesn't shorten it
        #expect(limits.resumesAt(RateLimits.core, now: now) == reset)
        #expect(throws: GitHubClient.ClientError.self) { try limits.check(RateLimits.core, now: now) }
        #expect(limits.resumesAt(RateLimits.core, now: reset.addingTimeInterval(1)) == nil)
    }

    @Test func message() {
        let text = GitHubClient.ClientError.rateLimited(until: reset).localizedDescription
        #expect(text.hasPrefix("GitHub rate limit, resuming at "))
    }
}

@Suite struct RotationTests {
    @Test func fewReposAreAllCheckedEveryTime() {
        let repos = (0..<10).map { "a/r\($0)" }
        let turn = ChosenRepos.rotation(repos, offset: 7)
        #expect(turn.turn == repos && turn.next == 0)
    }

    @Test func manyReposTakeTurns() {
        let repos = (0..<12).map { "a/r\($0)" }
        let first = ChosenRepos.rotation(repos, offset: 0)
        #expect(first.turn == Array(repos[0..<10]) && first.next == 10)
        let second = ChosenRepos.rotation(repos, offset: first.next)
        #expect(second.turn == ["a/r10", "a/r11"] + repos[0..<8] && second.next == 8)
        // Fewer repos than the offset (some were unchosen meanwhile) wraps around.
        #expect(ChosenRepos.rotation(Array(repos.prefix(11)), offset: 25).turn.first == "a/r3")
    }
}

@Suite struct DeploysPerEnvironmentTests {
    private func deployment(_ environment: String, sha: String, at: String) -> String {
        """
        {"environment": "\(environment)", "commitOid": "\(sha)", "createdAt": "\(at)", "creator": {"login": "mona"},
         "state": "ACTIVE", "latestStatus": {"state": "SUCCESS", "createdAt": "\(at)", "logUrl": ""}}
        """
    }

    @Test func queries() {
        let first = WorkClient.deploymentsQuery(repoCount: 1)
        #expect(first.contains("environments(first: 20) { nodes { name } }"))
        #expect(first.contains("deployments(first: 30, orderBy: {field: CREATED_AT, direction: DESC})"))
        let second = WorkClient.latestDeploymentsQuery([(repoIndex: 2, environments: ["production", "preview"])])
        #expect(second.contains("query($o2: String!, $n2: String!, $e2_0: String!, $e2_1: String!)"))
        #expect(second.contains("r2: repository(owner: $o2, name: $n2)"))
        #expect(second.contains("e1: deployments(environments: [$e2_1], first: 1, orderBy: {field: CREATED_AT, direction: DESC})"))
    }

    // A busy staging fills the newest 30: production's latest comes from the second request.
    @Test func busyRepoKeepsItsProductionRow() throws {
        let staging = (0..<30).map { deployment("staging", sha: "s\($0)", at: "2026-11-29T10:\(String(format: "%02d", $0)):00Z") }
        let first = Data("""
        {"data": {"r0": {"defaultBranchRef": {"name": "main", "target": {"oid": "head"}},
          "environments": {"nodes": [{"name": "production"}, {"name": "staging"}, {"name": "preview"}]},
          "deployments": {"nodes": [\(staging.joined(separator: ","))]}}}}
        """.utf8)
        let onlyFirst = try WorkClient.deployments(json: first, repos: ["a/api"])
        #expect(onlyFirst.missing["a/api"] == ["production", "preview"])

        let second = Data("""
        {"data": {"r0": {"e0": {"nodes": [\(deployment("production", sha: "p1", at: "2026-11-20T09:00:00Z"))]}, "e1": null}},
         "errors": [{"message": "timeout", "path": ["r0", "e1"]}]}
        """.utf8)
        let fetch = try WorkClient.deployments(json: first, latest: second, repos: ["a/api"])
        let api = try #require(fetch.repos["a/api"])
        let latest = Deployment.latestPerEnvironment(api.deployments)
        #expect(latest.map(\.environment) == ["production", "staging"])
        #expect(latest.first { $0.environment == "staging" }?.sha == "s29")
        #expect(api.environmentsIncomplete)  // preview errored: the store keeps the last one it saw
        #expect(fetch.errors == ["timeout"])
    }

    @Test func noSecondRequestWhenEveryEnvironmentIsCovered() throws {
        let json = Data("""
        {"data": {"r0": {"defaultBranchRef": null, "environments": {"nodes": [{"name": "production"}]},
          "deployments": {"nodes": [\(deployment("production", sha: "p1", at: "2026-11-20T09:00:00Z"))]}}}}
        """.utf8)
        let fetch = try WorkClient.deployments(json: json, repos: ["a/api"])
        #expect(fetch.missing.isEmpty && fetch.repos["a/api"]?.environmentsIncomplete == false)
    }
}

@Suite struct WebLinkTests {
    @Test func onlyWebPages() {
        #expect(WebLink.isSafe(URL(string: "https://github.com/a/b/actions/runs/1")))
        #expect(WebLink.isSafe(URL(string: "http://ci.example.com/job/1")))
        #expect(!WebLink.isSafe(URL(string: "file:///etc/hosts")))
        #expect(!WebLink.isSafe(URL(string: "javascript:alert(1)")))
        #expect(!WebLink.isSafe(URL(string: "x-apple.systempreferences:com.apple.Security")))
        #expect(!WebLink.isSafe(URL(string: "https:///no-host")))
        #expect(!WebLink.isSafe(nil))
    }

    @Test func logButtonSkipsUnsafeCheckLinks() {
        let checks = [PRCheck(name: "evil", state: .failed, url: URL(string: "file:///Applications/Calculator.app"), startedAt: now,
                              completedAt: now)]
        #expect(pull(mergeable: .mergeable, checks: checks).failingLogURL == prURL.appending(path: "checks"))
    }
}

@Suite struct DemoContributionsTests {
    @Test func aFullYearEndingToday() {
        let snapshot = DemoData.contributions(login: "mona", now: now)
        #expect(snapshot.days.count == 365)
        #expect(snapshot.today.date == DayFormat.string(now))
        #expect(snapshot.totalContributions > 0)
        #expect(DemoData.contributions(login: "mona", now: now).totalContributions == snapshot.totalContributions)
    }
}
