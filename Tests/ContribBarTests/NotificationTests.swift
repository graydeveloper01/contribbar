import Foundation
import Testing
@testable import ContribBar

private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

private func pr(_ number: Int, repo: String = "mona/contribbar", ci: CIStatus = .passed, decision: ReviewDecision? = .reviewRequired,
                sha: String = "abc1234", checks: Int = 9, failed: Int = 0, draft: Bool = false) -> WorkSnapshot.PR {
    let chip = ReviewChip.of(isDraft: draft, decision: decision, mergeable: .mergeable, ci: ci)
    var pr = WorkSnapshot.PR(id: URL(string: "https://github.com/\(repo)/pull/\(number)")!, repository: repo, number: number,
                             title: "PR \(number)", headSHA: sha, ci: ci, chip: chip, reviewDecision: decision,
                             failedChecks: failed, checkCount: checks)
    pr.mergeable = .mergeable
    return pr
}

private func request(_ number: Int, team: Bool = false, author: String? = "lena", at: TimeInterval = 600) -> WorkSnapshot.ReviewRequest {
    WorkSnapshot.ReviewRequest(id: URL(string: "https://github.com/acme/web/pull/\(number)")!, repository: "acme/web", number: number,
                               title: "Fix popover clipping", author: author, requestedAt: now.addingTimeInterval(-at), viaTeam: team)
}

private func environment(_ name: String, _ state: Deployment.State?, sha: String = "7c2e1195d0aa", created: TimeInterval = 600,
                         approvalRun: Int? = nil) -> WorkSnapshot.Environment {
    WorkSnapshot.Environment(repository: "acme/web", name: name,
                             deploymentKey: state.map { _ in "\(sha)@\(Int(created))" }, state: state, sha: sha,
                             approvalRunID: approvalRun, approvalSHA: approvalRun.map { _ in sha }, workflowFile: "release.yml",
                             url: URL(string: "https://github.com/acme/web/actions/runs/\(approvalRun ?? 1)")!)
}

private func snapshot(_ yours: [WorkSnapshot.PR] = [], requests: [WorkSnapshot.ReviewRequest] = [],
                      deploys: [WorkSnapshot.Environment]? = nil) -> WorkSnapshot {
    WorkSnapshot(yours: yours, reviewRequests: requests, deploys: deploys.map { ["acme/web": $0] })
}

private var all: NotificationSettings {
    var settings = NotificationSettings.defaults
    settings.deployFinished = true
    return settings
}

@Suite struct NotificationDiffTests {
    @Test func ciFailure() {
        var failing = pr(42, ci: .failed, decision: .changesRequested, failed: 2)
        failing.failedJob = "test (macos-26)"
        failing.failedStep = "GitHubClientTests"
        failing.failureURL = URL(string: "https://github.com/mona/contribbar/actions/runs/4/job/1")
        let events = NotificationEvents.diff(old: snapshot([pr(42, ci: .running, decision: .changesRequested)]),
                                             new: snapshot([failing]), settings: .defaults)
        #expect(events.count == 1)
        #expect(events[0].kind == .ciFailed)
        #expect(events[0].id == "ci-failed:mona/contribbar#42:abc1234")
        #expect(events[0].title == "CI failed · contribbar #42")
        #expect(events[0].body == "test (macos-26) failed in GitHubClientTests. 2 of 9 checks failed.")
        #expect(events[0].url == failing.failureURL)
        // Still failing next time: nothing new.
        #expect(NotificationEvents.diff(old: snapshot([failing]), new: snapshot([failing]), settings: .defaults).isEmpty)
    }

    @Test func ciFailureBodyFallbacks() {
        var p = pr(1, ci: .failed, checks: 1, failed: 1)
        p.firstFailedCheck = "lint"
        #expect(NotificationEvents.ciFailureBody(p) == "lint failed. 1 of 1 check failed.")
        // Failing past the first 50 checks (GitHub's rollup only).
        #expect(NotificationEvents.ciFailureBody(pr(1, ci: .failed, failed: 0)) == "Checks failed on “PR 1”.")
    }

    @Test func readyToMerge() {
        let events = NotificationEvents.diff(old: snapshot([pr(318, repo: "acme/api", ci: .running, decision: .approved, checks: 14)]),
                                             new: snapshot([pr(318, repo: "acme/api", decision: .approved, checks: 14)]),
                                             settings: .defaults)
        #expect(events.map(\.kind) == [.readyToMerge])
        #expect(events[0].title == "Ready to merge · api #318")
        #expect(events[0].body == "All 14 checks passed and it's approved.")
        #expect(events[0].url.absoluteString == "https://github.com/acme/api/pull/318")
    }

    @Test func changesRequested() {
        let events = NotificationEvents.diff(old: snapshot([pr(42)]), new: snapshot([pr(42, decision: .changesRequested)]),
                                             settings: .defaults)
        #expect(events.map(\.kind) == [.changesRequested])
        #expect(events[0].title == "Changes requested · contribbar #42")
    }

    @Test func newPullRequestIsABaseline() {
        // Opened (or shown again by a filter) already failing: not a transition.
        #expect(NotificationEvents.diff(old: snapshot(), new: snapshot([pr(7, ci: .failed, failed: 1)]), settings: .defaults).isEmpty)
    }

    @Test func reviewRequested() {
        let events = NotificationEvents.diff(old: snapshot(), new: snapshot(requests: [request(1211)]), settings: .defaults)
        #expect(events.map(\.kind) == [.reviewRequested])
        #expect(events[0].title == "Review requested · web #1211")
        #expect(events[0].body == "@lena asked you to review “Fix popover clipping”.")
        #expect(events[0].id.hasPrefix("review:acme/web#1211:"))
    }

    @Test func teamRequestsFollowTheFilter() {
        let team = snapshot(requests: [request(880, team: true)])
        #expect(NotificationEvents.diff(old: snapshot(), new: team, settings: .defaults).isEmpty)
        let on = NotificationEvents.diff(old: snapshot(), new: team, settings: .defaults, includeTeamRequests: true)
        #expect(on.map(\.body) == ["@lena asked your team to review “Fix popover clipping”."])
        // Turning the filter on doesn't make the team's existing requests news.
        #expect(NotificationEvents.diff(old: team, new: team, settings: .defaults, includeTeamRequests: true).isEmpty)
        // Asked by name after only through a team (filter off): news.
        let direct = NotificationEvents.diff(old: team, new: snapshot(requests: [request(880)]), settings: .defaults)
        #expect(direct.map(\.kind) == [.reviewRequested])
    }

    @Test func deployApproval() {
        let old = snapshot(deploys: [environment("production", .deployed)])
        let new = snapshot(deploys: [environment("production", .waiting, approvalRun: 960)])
        let events = NotificationEvents.diff(old: old, new: new, settings: .defaults)
        #expect(events.map(\.kind) == [.deployApproval])
        #expect(events[0].title == "Deploy waiting for you · acme/web")
        #expect(events[0].body == "release.yml wants to deploy 7c2e119 to production.")
        #expect(events[0].id == "deploy-approval:acme/web/production:960")
        #expect(events[0].url.absoluteString == "https://github.com/acme/web/actions/runs/960")
        #expect(NotificationEvents.diff(old: new, new: new, settings: .defaults).isEmpty)
    }

    @Test func deploysOnlyInReposAlreadyWatched() {
        let new = snapshot(deploys: [environment("production", .waiting, approvalRun: 960)])
        // Deploys not loaded before, or the repo was just chosen.
        #expect(NotificationEvents.diff(old: snapshot(), new: new, settings: .defaults).isEmpty)
        let otherRepo = WorkSnapshot(deploys: ["acme/api": []])
        #expect(NotificationEvents.diff(old: otherRepo, new: new, settings: .defaults).isEmpty)
    }

    @Test func deployFinishedIsOffByDefault() {
        let old = snapshot(deploys: [environment("staging", .inProgress)])
        let done = snapshot(deploys: [environment("staging", .deployed)])
        #expect(NotificationEvents.diff(old: old, new: done, settings: .defaults).isEmpty)

        let events = NotificationEvents.diff(old: old, new: done, settings: all)
        #expect(events.map(\.title) == ["Deployed · acme/web"])
        #expect(events[0].body == "7c2e119 is live on staging.")
        let failed = NotificationEvents.diff(old: old, new: snapshot(deploys: [environment("staging", .failed)]), settings: all)
        #expect(failed.map(\.title) == ["Deploy failed · acme/web"])
        // Started and finished between two polls.
        let quick = NotificationEvents.diff(old: snapshot(deploys: [environment("staging", .deployed, sha: "1111111", created: 9000)]),
                                            new: done, settings: all)
        #expect(quick.map(\.kind) == [.deployFinished])
        #expect(NotificationEvents.diff(old: done, new: done, settings: all).isEmpty)
    }

    @Test func settingsTurnKindsOff() {
        var settings = NotificationSettings.defaults
        settings.ciFailed = false
        let events = NotificationEvents.diff(old: snapshot([pr(1, ci: .running)]), new: snapshot([pr(1, ci: .failed, failed: 1)]),
                                             settings: settings)
        #expect(events.isEmpty)
    }

    @Test func settingsPersistence() {
        let defaults = MemoryDefaults()
        #expect(NotificationSettings.load(from: defaults) == .defaults)
        #expect(NotificationSettings.defaults.anyOn && !NotificationSettings.defaults.deployFinished)
        all.save(to: defaults)
        #expect(NotificationSettings.load(from: defaults) == all)
        NotificationSettings.defaults.save(to: defaults)
        #expect(defaults.object(forKey: NotificationSettings.key) == nil)
        defaults.set(Data(#"{"ciFailed":false}"#.utf8), forKey: NotificationSettings.key)
        var expected = NotificationSettings.defaults
        expected.ciFailed = false
        #expect(NotificationSettings.load(from: defaults) == expected)
    }
}

@Suite struct NotificationTrackerTests {
    @Test func firstPollIsTheBaseline() {
        var tracker = NotificationTracker()
        #expect(tracker.update(snapshot([pr(1, ci: .failed, failed: 1)], requests: [request(5)]), partial: false,
                               settings: .defaults, includeTeamRequests: false).isEmpty)
        #expect(tracker.update(snapshot([pr(1, ci: .failed, failed: 1)], requests: [request(5), request(6)]), partial: false,
                               settings: .defaults, includeTeamRequests: false).map(\.kind) == [.reviewRequested])
    }

    @Test func resetMakesTheNextPollABaseline() {
        var tracker = NotificationTracker()
        _ = tracker.update(snapshot([pr(1, ci: .running)]), partial: false, settings: .defaults, includeTeamRequests: false)
        tracker.reset()  // account change, or Work ready again
        #expect(tracker.update(snapshot([pr(1, ci: .failed, failed: 1)]), partial: false, settings: .defaults,
                               includeTeamRequests: false).isEmpty)
    }

    @Test func partialErrorGapIsNotNews() {
        var tracker = NotificationTracker()
        let full = snapshot(requests: [request(1211)], deploys: [environment("production", .waiting, approvalRun: 960)])
        _ = tracker.update(full, partial: false, settings: all, includeTeamRequests: false)
        // A poll with errors loses the request and the environment…
        #expect(tracker.update(snapshot(deploys: []), partial: true, settings: all, includeTeamRequests: false).isEmpty)
        // …which come back next time: not new.
        #expect(tracker.update(full, partial: false, settings: all, includeTeamRequests: false).isEmpty)
    }

    @Test func cleanPollForgetsWhatsGone() {
        var tracker = NotificationTracker()
        _ = tracker.update(snapshot(requests: [request(1211, at: 600)]), partial: false, settings: .defaults, includeTeamRequests: false)
        _ = tracker.update(snapshot(), partial: false, settings: .defaults, includeTeamRequests: false)  // reviewed
        // Requested again later: news.
        let again = tracker.update(snapshot(requests: [request(1211, at: 60)]), partial: false, settings: .defaults,
                                   includeTeamRequests: false)
        #expect(again.map(\.kind) == [.reviewRequested])
    }

    @Test func sameIdentifierIsSentOnce() {
        var tracker = NotificationTracker()
        let running = snapshot([pr(1, ci: .running)]), failed = snapshot([pr(1, ci: .failed, failed: 1)])
        _ = tracker.update(running, partial: false, settings: .defaults, includeTeamRequests: false)
        #expect(tracker.update(failed, partial: false, settings: .defaults, includeTeamRequests: false).count == 1)
        // Re-run on the same commit, failing again: already announced.
        _ = tracker.update(running, partial: false, settings: .defaults, includeTeamRequests: false)
        #expect(tracker.update(failed, partial: false, settings: .defaults, includeTeamRequests: false).isEmpty)
        // A new commit that fails is news.
        _ = tracker.update(snapshot([pr(1, ci: .running, sha: "def5678")]), partial: false, settings: .defaults, includeTeamRequests: false)
        #expect(tracker.update(snapshot([pr(1, ci: .failed, sha: "def5678", failed: 1)]), partial: false, settings: .defaults,
                               includeTeamRequests: false).count == 1)
    }

    @Test func dedupeSurvivesReset() {
        var tracker = NotificationTracker()
        _ = tracker.update(snapshot([pr(1, ci: .running)]), partial: false, settings: .defaults, includeTeamRequests: false)
        #expect(tracker.update(snapshot([pr(1, ci: .failed, failed: 1)]), partial: false, settings: .defaults,
                               includeTeamRequests: false).count == 1)
        tracker.reset()
        _ = tracker.update(snapshot([pr(1, ci: .running)]), partial: false, settings: .defaults, includeTeamRequests: false)
        #expect(tracker.update(snapshot([pr(1, ci: .failed, failed: 1)]), partial: false, settings: .defaults,
                               includeTeamRequests: false).isEmpty)
    }
}

@Suite struct WorkSnapshotTests {
    @Test func buildsFromStoreState() {
        let lists = DemoData.pullRequests(now: now)
        let sections = PRSections.make(lists, filters: .defaults, chosenRepos: [])
        let snapshot = WorkSnapshot.make(yours: sections.yours, lists: lists, ciRuns: DemoData.ciRuns(now: now),
                                         deployRepos: DemoData.deploys(now: now))
        let failing = snapshot.yours.first { $0.number == 42 }
        #expect(failing?.failedJob == "test")
        #expect(failing?.failedStep == "GitHubClientTests")
        #expect(failing?.failedChecks == 2)
        #expect(snapshot.reviewRequests.count == 8)
        #expect(snapshot.reviewRequests.filter(\.viaTeam).count == 6)
        let production = snapshot.deploys?["acme/web"]?.first { $0.name == "production" }
        #expect(production?.approvalRunID == 960)
        #expect(production?.workflowFile == "release.yml")
    }
}
