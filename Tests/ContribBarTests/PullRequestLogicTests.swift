import Foundation
import Testing
@testable import ContribBar

private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

private func check(_ state: PRCheck.State, _ name: String = "c", url: String? = nil) -> PRCheck {
    PRCheck(name: name, state: state, url: url.flatMap(URL.init(string:)), startedAt: nil, completedAt: nil)
}

private func pr(
    _ number: Int,
    repo: String = "acme/app",
    draft: Bool = false,
    updated: TimeInterval = 0,
    created: TimeInterval = 0,
    requested: TimeInterval? = nil,
    decision: ReviewDecision? = nil,
    mergeable: Mergeable = .mergeable,
    checks: [PRCheck] = [],
    rollup: String? = nil
) -> PullRequest {
    PullRequest(
        number: number, title: "PR \(number)", url: URL(string: "https://github.com/\(repo)/pull/\(number)")!,
        isDraft: draft, createdAt: now.addingTimeInterval(-created), updatedAt: now.addingTimeInterval(-updated),
        repository: repo, author: "someone", reviewDecision: decision, mergeable: mergeable, additions: 1, deletions: 1,
        checks: checks, checkCount: checks.count, rollupState: rollup,
        reviewRequestedAt: requested.map { now.addingTimeInterval(-$0) }
    )
}

@Suite struct CIStatusTests {
    @Test func failedBeatsRunningBeatsPassed() {
        #expect(CIStatus.of([check(.passed), check(.running), check(.failed)], rollupState: nil) == .failed)
        #expect(CIStatus.of([check(.passed), check(.running)], rollupState: nil) == .running)
        #expect(CIStatus.of([check(.passed), check(.skipped)], rollupState: nil) == .passed)
        #expect(CIStatus.of([], rollupState: nil) == .none)
    }

    @Test func fallsBackToRollupState() {
        #expect(CIStatus.of([], rollupState: "FAILURE") == .failed)
        #expect(CIStatus.of([], rollupState: "PENDING") == .running)
        #expect(CIStatus.of([], rollupState: "SUCCESS") == .passed)
    }

    @Test func checkRunStates() {
        #expect(PRCheck.checkRunState(status: "IN_PROGRESS", conclusion: nil) == .running)
        #expect(PRCheck.checkRunState(status: "QUEUED", conclusion: nil) == .running)
        #expect(PRCheck.checkRunState(status: "COMPLETED", conclusion: "SUCCESS") == .passed)
        #expect(PRCheck.checkRunState(status: "COMPLETED", conclusion: "NEUTRAL") == .passed)
        #expect(PRCheck.checkRunState(status: "COMPLETED", conclusion: "SKIPPED") == .skipped)
        #expect(PRCheck.checkRunState(status: "COMPLETED", conclusion: "TIMED_OUT") == .failed)
        #expect(PRCheck.checkRunState(status: "COMPLETED", conclusion: "CANCELLED") == .failed)
        #expect(PRCheck.statusContextState("EXPECTED") == .running)
        #expect(PRCheck.statusContextState("ERROR") == .failed)
    }

    @Test func logURLIsFirstFailingCheck() {
        let failing = pr(1, checks: [check(.passed, url: "https://x/ok"), check(.failed, url: "https://x/bad1"), check(.failed, url: "https://x/bad2")])
        #expect(failing.failingLogURL == URL(string: "https://x/bad1"))
        let noURL = pr(2, checks: [check(.failed)])
        #expect(noURL.failingLogURL == URL(string: "https://github.com/acme/app/pull/2/checks"))
        #expect(pr(3, checks: [check(.passed, url: "https://x/ok")]).failingLogURL == nil)
    }
}

@Suite struct ReviewChipTests {
    @Test func chips() {
        #expect(ReviewChip.of(isDraft: true, decision: .approved, mergeable: .mergeable, ci: .passed) == .draft)
        #expect(ReviewChip.of(isDraft: false, decision: .changesRequested, mergeable: .conflicting, ci: .failed) == .changesRequested)
        #expect(ReviewChip.of(isDraft: false, decision: .approved, mergeable: .conflicting, ci: .passed) == .conflicts)
        #expect(ReviewChip.of(isDraft: false, decision: .approved, mergeable: .mergeable, ci: .passed) == .readyToMerge)
        #expect(ReviewChip.of(isDraft: false, decision: .approved, mergeable: .mergeable, ci: .running) == .approved)
        #expect(ReviewChip.of(isDraft: false, decision: .approved, mergeable: .unknown, ci: .passed) == .approved)
        #expect(ReviewChip.of(isDraft: false, decision: .reviewRequired, mergeable: .mergeable, ci: .passed) == .reviewPending)
        #expect(ReviewChip.of(isDraft: false, decision: nil, mergeable: .mergeable, ci: .passed) == nil)
    }
}

@Suite struct SortingTests {
    @Test func yoursWorstFirstThenRecentDraftsLast() {
        let sorted = PRSections.sortYours([
            pr(1, updated: 10, checks: [check(.passed)]),
            pr(2, draft: true, updated: 1, checks: [check(.failed)]),
            pr(3, updated: 50, checks: [check(.running)]),
            pr(4, updated: 100, checks: [check(.failed)]),
            pr(5, updated: 5, checks: [check(.passed)]),
            pr(6, updated: 1),
        ])
        #expect(sorted.map(\.number) == [4, 3, 5, 1, 6, 2])
    }

    @Test func reviewsOldestRequestFirst() {
        let sorted = PRSections.sortReviews([
            pr(1, created: 9000, requested: 100),
            pr(2, created: 500),  // never saw the request event: falls back to when the PR was opened
            pr(3, created: 9000, requested: 3000),
        ])
        #expect(sorted.map(\.number) == [3, 2, 1])
    }
}

@Suite struct FilterTests {
    private let lists = PullRequestLists(
        authored: [pr(1), pr(2, draft: true), pr(3, repo: "other/repo")],
        assigned: [pr(1), pr(4)],
        directReviewRequests: [pr(10)],
        allReviewRequests: [pr(10), pr(11), pr(12)],
        involved: [pr(1), pr(10), pr(20)]
    )

    @Test func defaults() {
        let s = PRSections.make(lists, filters: .defaults, chosenRepos: [])
        #expect(Set(s.yours.map(\.number)) == [1, 2, 3, 4])
        #expect(s.reviews.map(\.number) == [10])
        #expect(s.involving == nil)
        #expect(s.teamOnlyCount == 2)
    }

    @Test func toggles() {
        var f = PRFilters.defaults
        f.assigned = false
        f.includeDrafts = false
        f.requestedFromTeams = true
        f.involves = true
        let s = PRSections.make(lists, filters: f, chosenRepos: [])
        #expect(Set(s.yours.map(\.number)) == [1, 3])
        #expect(Set(s.reviews.map(\.number)) == [10, 11, 12])
        #expect(s.involving?.map(\.number) == [20])  // already shown elsewhere: not repeated
    }

    @Test func chosenReposOnlyApplyWhenOnAndChosen() {
        var f = PRFilters.defaults
        f.onlyChosenRepos = true
        #expect(PRSections.make(lists, filters: f, chosenRepos: []).yours.count == 4)
        #expect(PRSections.make(lists, filters: f, chosenRepos: ["Other/Repo"]).yours.map(\.number) == [3])
    }

    @Test func persistence() {
        let defaults = MemoryDefaults()
        #expect(PRFilters.load(from: defaults) == .defaults)
        var f = PRFilters.defaults
        f.involves = true
        f.save(to: defaults)
        #expect(PRFilters.load(from: defaults) == f)
        PRFilters.defaults.save(to: defaults)
        #expect(defaults.object(forKey: PRFilters.key) == nil)
        // An older saved value missing newer keys keeps the defaults for those.
        defaults.set(Data(#"{"authored":false}"#.utf8), forKey: PRFilters.key)
        var expected = PRFilters.defaults
        expected.authored = false
        #expect(PRFilters.load(from: defaults) == expected)
    }

    @Test func summary() {
        #expect(WorkStore.summary(PRSections(yours: [pr(1), pr(2), pr(3)], reviews: [pr(4), pr(5)]))
            == "3 open pull requests · 2 reviews waiting on you")
        #expect(WorkStore.summary(PRSections(yours: [pr(1)], reviews: [])) == "1 open pull request")
    }
}

@Suite struct AvailabilityTests {
    private func account(_ login: String, scopes: Set<String>?) -> GitHubCLI.Status {
        .signedIn(.init(path: "/opt/homebrew/bin/gh", token: "t", login: login, scopes: scopes))
    }

    @Test func states() {
        #expect(WorkAvailability.resolve(.notInstalled, contributionsLogin: nil) == .ghNotInstalled)
        #expect(WorkAvailability.resolve(.signedOut(path: "/x/gh"), contributionsLogin: nil) == .ghSignedOut(path: "/x/gh"))
        #expect(WorkAvailability.resolve(account("mona", scopes: ["gist"]), contributionsLogin: nil)
            == .missingRepoScope(path: "/opt/homebrew/bin/gh", login: "mona"))
        #expect(WorkAvailability.resolve(account("mona", scopes: ["repo", "gist"]), contributionsLogin: "Mona") == .ready("mona"))
        #expect(WorkAvailability.resolve(account("mona", scopes: nil), contributionsLogin: nil) == .ready("mona"))  // fine-grained
        #expect(WorkAvailability.resolve(account("mona", scopes: ["repo"]), contributionsLogin: "torvalds") == .accountMismatch(ghLogin: "mona"))
    }

    @Test func scopesHeader() {
        #expect(GitHubCLI.parseScopes("gist, read:org, repo") == ["gist", "read:org", "repo"])
        #expect(GitHubCLI.parseScopes("") == [])
        #expect(GitHubCLI.parseScopes(nil) == nil)
    }

    @Test func accountDescriptionHidesToken() {
        let a = GitHubCLI.Account(path: "/gh", token: "gho_secret", login: "mona", scopes: ["repo"])
        #expect(!String(describing: a).contains("gho_secret"))
    }
}

@Suite struct RelativeAgeTests {
    @Test func strings() {
        #expect(RelativeAge.string(from: now.addingTimeInterval(-20), now: now) == "just now")
        #expect(RelativeAge.string(from: now.addingTimeInterval(-12 * 60), now: now) == "12m ago")
        #expect(RelativeAge.string(from: now.addingTimeInterval(-5 * 3600), now: now) == "5h ago")
        #expect(RelativeAge.string(from: now.addingTimeInterval(-26 * 3600), now: now) == "1 day ago")
        #expect(RelativeAge.string(from: now.addingTimeInterval(-50 * 3600), now: now) == "2 days ago")
    }
}

/// UserDefaults kept in memory, so tests never create `ContribBarTests.*` domains on disk (cfprefsd writes
/// a removed suite back out asynchronously, so removing one in teardown still left files behind).
final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]

    init() { super.init(suiteName: nil)! }

    override func object(forKey key: String) -> Any? { values[key] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
    override func data(forKey key: String) -> Data? { values[key] as? Data }
    override func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    override func dictionary(forKey key: String) -> [String: Any]? { values[key] as? [String: Any] }
}
