import Foundation
import Synchronization
import Testing
@testable import ContribBar

private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
private let utc: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}()

private func run(
    _ id: Int,
    repo: String = "acme/app",
    workflow: Int = 1,
    branch: String = "main",
    state: CIRun.State,
    started: TimeInterval,  // seconds ago
    created: TimeInterval? = nil,
    typical: TimeInterval? = nil,
    jobs: CIJobSummary? = nil
) -> CIRun {
    CIRun(id: id, attempt: 1, repository: repo, workflowID: workflow, workflowName: "CI", branch: branch, headSHA: "abc1234def",
          state: state, createdAt: now.addingTimeInterval(-(created ?? started)), startedAt: now.addingTimeInterval(-started),
          updatedAt: now.addingTimeInterval(-max(started - 60, 0)), url: URL(string: "https://github.com/\(repo)/actions/runs/\(id)")!,
          jobs: jobs, typical: typical)
}

private func job(_ name: String, _ status: String, _ conclusion: String? = nil, steps: [(String, String, String?)] = []) -> CIJob {
    CIJob(name: name, status: status, conclusion: conclusion, htmlURL: URL(string: "https://github.com/x/y/job/\(name)"),
          steps: steps.enumerated().map { CIJob.Step(name: $1.0, status: $1.1, conclusion: $1.2, number: $0 + 1) })
}

@Suite struct RunStateTests {
    @Test func states() {
        #expect(CIRun.state(status: "in_progress", conclusion: nil) == .running)
        #expect(CIRun.state(status: "queued", conclusion: nil) == .queued)
        #expect(CIRun.state(status: "requested", conclusion: nil) == .queued)
        #expect(CIRun.state(status: "waiting", conclusion: nil) == .waiting)
        #expect(CIRun.state(status: "completed", conclusion: "failure") == .completed(conclusion: "failure"))
    }

    @Test func failures() {
        #expect(run(1, state: .completed(conclusion: "failure"), started: 60).isFailure)
        #expect(run(1, state: .completed(conclusion: "timed_out"), started: 60).isFailure)
        #expect(!run(1, state: .completed(conclusion: "success"), started: 60).isFailure)
        // A cancellation is a failure only when a job failed (fail-fast); unknown until the jobs are in.
        let cancelled = run(1, state: .completed(conclusion: "cancelled"), started: 60)
        #expect(!cancelled.isFailure && cancelled.mightBeFailure)
        var failFast = cancelled
        failFast.jobs = CIJobSummary(jobName: "test", hasFailedJob: true)
        #expect(failFast.isFailure && !failFast.mightBeFailure)
        var superseded = cancelled
        superseded.jobs = CIJobSummary()
        #expect(!superseded.isFailure)
    }

    @Test func liveness() {
        #expect(run(1, state: .running, started: 120).isLive(now: now))
        #expect(!run(1, state: .running, started: 4 * 3600).isLive(now: now))  // stuck
        #expect(!run(1, state: .queued, started: 60).isLive(now: now))
        #expect(run(1, state: .queued, started: 60).keepsPollingFast(now: now))
        #expect(!run(1, state: .queued, started: 2 * 3600).keepsPollingFast(now: now))  // offline runner
        #expect(!run(1, state: .waiting, started: 60).keepsPollingFast(now: now))  // environment approval
    }
}

@Suite struct JobSummaryTests {
    @Test func runningJobAndStep() {
        let summary = CIJobSummary.make([
            job("lint", "completed", "success"),
            job("build-and-test", "in_progress", steps: [
                ("checkout", "completed", "success"), ("build", "completed", "success"), ("test (macos-26)", "in_progress", nil),
                ("upload", "queued", nil),
            ]),
        ])
        #expect(summary.jobName == "build-and-test")
        #expect(summary.stepName == "test (macos-26)")
        #expect(summary.stepIndex == 3 && summary.stepCount == 4)
        #expect(!summary.hasFailedJob)
    }

    @Test func betweenStepsShowsTheNextOne() {
        let summary = CIJobSummary.make([job("build", "in_progress", steps: [("a", "completed", "success"), ("b", "pending", nil)])])
        #expect(summary.stepName == "b" && summary.stepIndex == 2)
    }

    @Test func failedJobAndStep() {
        let summary = CIJobSummary.make([
            job("lint", "completed", "success"),
            job("test", "completed", "failure", steps: [("checkout", "completed", "success"), ("GitHubClientTests", "completed", "failure")]),
        ])
        #expect(summary.jobName == "test")
        #expect(summary.stepName == "GitHubClientTests")
        #expect(summary.logURL?.lastPathComponent == "test")
        #expect(summary.hasFailedJob)
    }
}

@Suite struct EstimateTests {
    @Test func median() {
        #expect(RunEstimate.median([]) == nil)
        #expect(RunEstimate.median([3, 1, 2]) == 2)
        #expect(RunEstimate.median([4, 1, 3, 2]) == 2.5)
        let runs = [(100.0, 340.0), (0, 250), (50, 290)].map {
            (startedAt: now.addingTimeInterval($0.0), updatedAt: now.addingTimeInterval($0.1))
        }
        #expect(RunEstimate.typical(runs) == 240)
    }

    @Test func progress() {
        #expect(RunEstimate.progress(elapsed: 192, typical: 245) == .remaining(53, fraction: 192.0 / 245))
        #expect(RunEstimate.progress(elapsed: 380, typical: 310) == .over(70))
        #expect(RunEstimate.progress(elapsed: 72, typical: nil) == .elapsed(72))
    }

    @Test func labels() {
        #expect(RunEstimate.remainingLabel(53) == "~53 s left")
        #expect(RunEstimate.remainingLabel(110) == "~2 min left")
        #expect(RunEstimate.overLabel(70) == "1m 10s over usual")
        #expect(RunEstimate.overLabel(40) == "40s over usual")
        #expect(RunEstimate.duration(245) == "4m 05s")
        #expect(RunEstimate.duration(3720) == "1h 02m")
        #expect(RunEstimate.clock(53) == "0:53")
        #expect(RunEstimate.clock(724) == "12:04")
        #expect(RunEstimate.shortOver(20) == "1m over")
        #expect(RunEstimate.shortOver(130) == "2m over")
    }
}

@Suite struct CISummaryTests {
    @Test func rowsCountsAndTypical() {
        let runs = [
            run(1, workflow: 1, branch: "feat", state: .running, started: 192, typical: 245),
            run(2, workflow: 2, state: .running, started: 380, typical: 310),
            run(3, workflow: 3, branch: "fix", state: .queued, started: 41, typical: 45),
            run(4, workflow: 1, branch: "bug", state: .completed(conclusion: "failure"), started: 1300, typical: 245),
            run(5, workflow: 1, state: .completed(conclusion: "success"), started: 2000, typical: 245),
        ]
        let summary = CISummary.make(runs, now: now, calendar: utc)
        #expect(summary.rows.map(\.id) == [1, 2, 3, 4])  // on time, then late, then queued, then failed
        #expect(summary.running == 2 && summary.queued == 1)
        #expect(summary.failedToday == 1 && summary.startedToday == 5)
        #expect(summary.typicalBuild == 245)
        #expect(summary.subtitle == "2 runs in progress · 1 queued · 1 failed today")
    }

    @Test func fixedAndOldFailuresAreHidden() {
        let runs = [
            run(1, state: .completed(conclusion: "failure"), started: 3000),
            run(2, state: .completed(conclusion: "success"), started: 1000),  // same workflow and branch, newer: fixed
            run(3, branch: "other", state: .completed(conclusion: "failure"), started: 3 * 86_400),  // not today
        ]
        let summary = CISummary.make(runs, now: now, calendar: utc)
        #expect(summary.rows.isEmpty)
        #expect(summary.failedToday == 1)  // still counted
    }

    @Test func repositoryFilter() {
        let runs = [run(1, repo: "a/one", state: .running, started: 10), run(2, repo: "b/two", state: .queued, started: 10)]
        #expect(CISummary.make(runs, repository: "b/two", now: now).rows.map(\.id) == [2])
        #expect(CISummary.repositories(runs) == ["a/one", "b/two"])
    }
}

@Suite struct ChosenReposTests {
    @Test func defaultIsRecentReposWithWorkflows() {
        let day = 86_400.0
        func repo(_ name: String, _ pushed: Double, workflows: Bool = true) -> RepoInfo {
            RepoInfo(nameWithOwner: name, pushedAt: now.addingTimeInterval(-pushed), defaultBranch: "main",
                     hasWorkflows: workflows, hasDeployments: false)
        }
        let repos = [repo("a/old", 40 * day), repo("a/new", day), repo("a/none", day, workflows: false), repo("a/mid", 10 * day)]
        #expect(ChosenRepos.defaultChoice(repos, now: now) == ["a/new", "a/mid"])
        let many = (0..<20).map { repo("a/r\($0)", Double($0) * 3600) }
        #expect(ChosenRepos.defaultChoice(many, now: now).count == ChosenRepos.defaultLimit)
    }

    // `ownerAffiliations` defaults to [OWNER, COLLABORATOR]: without it, org-owned repos never reach the picker.
    @Test func repoListIncludesOrganizationRepos() {
        let query = WorkClient.reposQuery
        #expect(query.contains("affiliations: [OWNER, COLLABORATOR, ORGANIZATION_MEMBER]"))
        #expect(query.contains("ownerAffiliations: [OWNER, COLLABORATOR, ORGANIZATION_MEMBER]"))
        #expect(query.contains("repositories(first: 100, after: $after, orderBy: {field: PUSHED_AT, direction: DESC}"))
    }

    // Pages of 100 until GitHub says there are no more, at most five: exactly 100 is one request, 101 two.
    @Test(arguments: [(total: 100, requests: 1, listed: 100), (101, 2, 101), (499, 5, 499), (500, 5, 500), (750, 5, 500)])
    func repoListPaging(total: Int, requests: Int, listed: Int) async throws {
        let token = "paging-\(total)"
        let client = WorkClient(token: token, session: ReposStub.session(token: token, total: total), retryDelays: [])
        let list = try await client.repositories(now: now)
        #expect(list.repos.count == listed)
        #expect(Set(list.repos.map(\.nameWithOwner)).count == listed)
        #expect(list.repos.first?.nameWithOwner == "acme/r0")
        #expect(list.totalCount == total)
        #expect(ReposStub.requests(token: token) == requests)
    }

    @Test func savedOnlyAfterEditing() {
        let defaults = MemoryDefaults()
        #expect(ChosenRepos.saved(in: defaults) == nil)
        ChosenRepos.save([], branches: [:], to: defaults)
        #expect(ChosenRepos.saved(in: defaults) == [])  // an emptied list stays empty, not the default
        ChosenRepos.save(["a/b"], branches: ["a/b": "trunk"], to: defaults)
        #expect(ChosenRepos.saved(in: defaults) == ["a/b"])
        #expect(ChosenRepos.savedBranches(in: defaults) == ["a/b": "trunk"])
    }

    @Test func compactAge() {
        #expect(CompactAge.string(from: now.addingTimeInterval(-12 * 60), now: now) == "12m ago")
        #expect(CompactAge.string(from: now.addingTimeInterval(-2 * 3600), now: now) == "2h ago")
        #expect(CompactAge.string(from: now.addingTimeInterval(-5 * 86_400), now: now) == "5d ago")
        #expect(CompactAge.string(from: now.addingTimeInterval(-14 * 86_400), now: now) == "2w ago")
        #expect(CompactAge.string(from: now.addingTimeInterval(-364 * 86_400), now: now) == CompactAge.widest)
    }
}

@Suite struct RESTTests {
    @Test func queryEncoding() {
        let url = WorkClient.restURL("/repos/a/b/actions/runs", query: ["branch": "feat/x+y&z", "per_page": "20"])
        #expect(url.absoluteString == "https://api.github.com/repos/a/b/actions/runs?branch=feat%2Fx%2By%26z&per_page=20")
    }

    @Test func cacheIsBoundedBySizeAndEvictsLeastRecentlyUsed() {
        let cache = RESTCache(maxBytes: 300)
        func url(_ index: Int) -> URL { URL(string: "https://x/\(index)")! }
        for index in 0..<3 { cache.store(url: url(index), etag: "e\(index)", body: Data(count: 100)) }
        #expect(cache.bytes == 300)
        _ = cache.entry(for: url(0))  // used, so 1 is now the least recently used
        cache.store(url: url(3), etag: "e3", body: Data(count: 100))
        #expect(cache.entry(for: url(1)) == nil)
        #expect(cache.entry(for: url(0))?.etag == "e0" && cache.entry(for: url(3))?.etag == "e3")
        #expect(cache.bytes == 300)
        // Replacing an entry counts its new size only; a body bigger than the whole cache isn't kept.
        cache.store(url: url(3), etag: "e3b", body: Data(count: 50))
        #expect(cache.bytes == 250)
        cache.store(url: url(9), etag: "big", body: Data(count: 301))
        #expect(cache.entry(for: url(9)) == nil && cache.bytes == 250)
    }
}

/// Answers the repo-list query with `total` repos in pages of 100, cursors being the next offset. Tests run in
/// parallel, so each one is told apart by its token.
private final class ReposStub: URLProtocol {
    private static let totals = Mutex<[String: Int]>([:])
    private static let counts = Mutex<[String: Int]>([:])

    static func session(token: String, total: Int) -> URLSession {
        totals.withLock { $0["bearer \(token)"] = total }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReposStub.self]
        return URLSession(configuration: configuration)
    }

    static func requests(token: String) -> Int { counts.withLock { $0["bearer \(token)"] ?? 0 } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let key = request.value(forHTTPHeaderField: "Authorization") ?? ""
        Self.counts.withLock { $0[key, default: 0] += 1 }
        let total = Self.totals.withLock { $0[key] } ?? 0
        let start = Int(Self.variables(request)["after"] ?? "") ?? 0
        let end = min(start + 100, total)
        let nodes = (start..<end).map { index in
            #"{"nameWithOwner": "acme/r\#(index)", "pushedAt": "2026-11-29T10:00:00Z", "defaultBranchRef": {"name": "main"},"#
                + #" "object": null, "deployments": {"totalCount": 0}}"#
        }
        let body = """
        {"data": {"viewer": {"repositories": {"totalCount": \(total),
          "pageInfo": {"hasNextPage": \(end < total), "endCursor": "\(end)"}, "nodes": [\(nodes.joined(separator: ","))]}}}}
        """
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    /// The body arrives as a stream inside a URLProtocol.
    private static func variables(_ request: URLRequest) -> [String: String] {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                guard read > 0 else { break }
                data.append(buffer, count: read)
            }
        }
        let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return payload?["variables"] as? [String: String] ?? [:]
    }
}
