import Foundation
import Synchronization
import Testing
@testable import ContribBar

// Regressions from the PR review: a baseline that grew on partial polls, rate limits shared across APIs, request
// times lost on a partial poll, a gh timeout read as "signed out", and a gh status read outdated by `gh auth switch`.

private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

private extension NotificationTracker {
    mutating func kinds(_ snapshot: WorkSnapshot, partial: Bool = false) -> [NotificationEvents.Kind] {
        var settings = NotificationSettings.defaults
        settings.deployFinished = true
        return update(snapshot, partial: partial, settings: settings, includeTeamRequests: false).map(\.kind)
    }
}

// MARK: - Notification baseline

@Suite struct CarriedBaselineTests {
    private func request(_ number: Int, requestedAt: Date) -> WorkSnapshot.ReviewRequest {
        WorkSnapshot.ReviewRequest(id: URL(string: "https://github.com/acme/web/pull/\(number)")!, repository: "acme/web",
                                   number: number, title: "Fix", author: "lena", requestedAt: requestedAt, viaTeam: false)
    }

    private func pr(_ number: Int) -> WorkSnapshot.PR {
        WorkSnapshot.PR(id: URL(string: "https://github.com/mona/app/pull/\(number)")!, repository: "mona/app", number: number,
                        title: "PR \(number)", headSHA: "abc", ci: .passed, chip: nil, reviewDecision: nil,
                        failedChecks: 0, checkCount: 1)
    }

    private func environment(_ name: String, approvalRun: Int?) -> WorkSnapshot.Environment {
        WorkSnapshot.Environment(repository: "acme/web", name: name, deploymentKey: "abc@1", state: .waiting, sha: "abc",
                                 approvalRunID: approvalRun, approvalSHA: approvalRun.map { _ in "abc" }, workflowFile: "release.yml",
                                 url: URL(string: "https://github.com/acme/web/actions/runs/\(approvalRun ?? 1)")!)
    }

    // Every poll since the request was reviewed has errors (an org whose SAML session keeps failing). Once the
    // request has aged out of the baseline, asking again is news.
    @Test func reRequestAfterAgingOutNotifies() {
        var tracker = NotificationTracker()
        var time = now
        _ = tracker.kinds(WorkSnapshot(reviewRequests: [request(5, requestedAt: now.addingTimeInterval(-3600))], takenAt: time))
        for _ in 0...WorkSnapshot.maxMissedPolls {
            time += 300
            #expect(tracker.kinds(WorkSnapshot(takenAt: time), partial: true).isEmpty)
        }
        #expect(tracker.baseline?.reviewRequests.isEmpty == true)
        time += 300
        let again = WorkSnapshot(reviewRequests: [request(5, requestedAt: time.addingTimeInterval(-60))], takenAt: time)
        #expect(tracker.kinds(again, partial: true) == [.reviewRequested])
    }

    // Requested again while it was only kept from before a partial poll: also news.
    @Test func reRequestWhileCarriedNotifies() {
        var tracker = NotificationTracker()
        _ = tracker.kinds(WorkSnapshot(reviewRequests: [request(5, requestedAt: now.addingTimeInterval(-3600))], takenAt: now))
        _ = tracker.kinds(WorkSnapshot(takenAt: now.addingTimeInterval(300)), partial: true)
        let time = now.addingTimeInterval(600)
        let again = WorkSnapshot(reviewRequests: [request(5, requestedAt: time.addingTimeInterval(-60))], takenAt: time)
        #expect(tracker.kinds(again, partial: true) == [.reviewRequested])
    }

    // Up to the limit, items missing from partial polls come back as they were, not as new. No `takenAt`, so
    // the re-entry cutoff can't hide a request that was dropped.
    @Test(arguments: 1...WorkSnapshot.maxMissedPolls)
    func partialGapsAreNotNews(gaps: Int) {
        var tracker = NotificationTracker()
        let full = WorkSnapshot(yours: [pr(1)], reviewRequests: [request(5, requestedAt: now.addingTimeInterval(-3600))],
                                deploys: ["acme/web": [environment("production", approvalRun: 960)]])
        _ = tracker.kinds(full)
        for _ in 0..<gaps {
            #expect(tracker.kinds(WorkSnapshot(deploys: ["acme/web": []]), partial: true).isEmpty)
        }
        #expect(tracker.kinds(full, partial: true).isEmpty)
    }

    @Test func baselineStaysBoundedOverManyPartialPolls() {
        var tracker = NotificationTracker()
        for index in 0..<200 {
            let poll = WorkSnapshot(yours: [pr(index)], reviewRequests: [request(index, requestedAt: now)],
                                    deploys: ["acme/web": [environment("env\(index)", approvalRun: nil)]])
            _ = tracker.kinds(poll, partial: index > 0)
        }
        let limit = 1 + WorkSnapshot.maxMissedPolls
        #expect(tracker.baseline?.yours.count == limit)
        #expect(tracker.baseline?.reviewRequests.count == limit)
        #expect(tracker.baseline?.deploys?["acme/web"]?.count == limit)
        #expect(tracker.baseline?.missedPolls.count == 3 * WorkSnapshot.maxMissedPolls)
        // A clean poll forgets everything carried.
        _ = tracker.kinds(WorkSnapshot())
        #expect(tracker.baseline?.missedPolls.isEmpty == true)
    }
}

// MARK: - Request time on a partial poll

@Suite struct RequestTimeKeptTests {
    private func node(_ extra: String) -> String {
        """
        {"number": 7, "title": "PR 7", "url": "https://github.com/a/b/pull/7", "isDraft": false,
         "createdAt": "2026-01-01T00:00:00Z", "updatedAt": "2026-01-02T00:00:00Z", "repository": {"nameWithOwner": "a/b"},
         "author": {"login": "mona"}, "reviewDecision": null, "mergeable": "MERGEABLE", "additions": 1, "deletions": 1,
         "commits": {"nodes": []}\(extra)}
        """
    }

    private let requested = """
        , "reviewRequests": {"nodes": [{"requestedReviewer": {"__typename": "User", "login": "mona"}}]},
        "timelineItems": {"nodes": [{"createdAt": "2026-01-01T10:00:00Z", "requestedReviewer": {"__typename": "User", "login": "mona"}}]}
        """

    private func body(requested: String, errors: String = "") -> Data {
        // The same PR is also yours (assigned), which has no request time.
        Data("""
        {"data": {"viewer": {"login": "mona"}, "authored": {"nodes": []}, "assigned": {"nodes": [\(node(""))]},
                  "direct": {"nodes": [\(requested)]}, "requested": {"nodes": [\(requested)]}}
         \(errors.isEmpty ? "" : ", \"errors\": \(errors)")}
        """.utf8)
    }

    @Test func timelineErrorKeepsTheRequestTime() throws {
        let first = try WorkClient.pullRequests(json: body(requested: node(requested)), includeInvolved: false)
        let at = ISO8601DateFormatter().date(from: "2026-01-01T10:00:00Z")
        #expect(first.lists.assigned[0].reviewRequestedAt == nil)
        #expect(first.lists.allReviewRequests[0].reviewRequestedAt == at)

        let errored = node(#", "reviewRequests": null, "timelineItems": null"#)
        let errors = #"[{"message": "timeout", "path": ["direct", "nodes", 0, "timelineItems"]}, {"message": "timeout", "path": ["requested", "nodes", 0, "timelineItems"]}]"#
        let second = try WorkClient.pullRequests(json: body(requested: errored, errors: errors), includeInvolved: false,
                                                 previous: first.lists)
        #expect(second.lists.directReviewRequests[0].reviewRequestedAt == at)
        #expect(second.lists.allReviewRequests[0].reviewRequestedAt == at)
    }
}

// MARK: - Rate limits per resource

@Suite struct RateLimitResourceTests {
    private let reset = now.addingTimeInterval(600)

    @Test func resourcesAreLimitedSeparately() {
        let limits = RateLimits()
        limits.record(reset, resource: RateLimits.core)
        #expect(throws: GitHubClient.ClientError.self) { try limits.check(RateLimits.core, now: now) }
        #expect(throws: Never.self) { try limits.check(RateLimits.graphQL, now: now) }
        let other = RateLimits()
        other.record(reset, resource: RateLimits.graphQL)
        #expect(throws: Never.self) { try other.check(RateLimits.core, now: now) }
        #expect(throws: GitHubClient.ClientError.self) { try other.check(RateLimits.graphQL, now: now) }
        #expect(other.limited(now: now) == [RateLimits.graphQL: reset])
    }

    @Test func searchCountsSeparately() {
        #expect(RateLimits.resource(forREST: URL(string: "https://api.github.com/search/issues?q=x")!) == RateLimits.search)
        #expect(RateLimits.resource(forREST: URL(string: "https://api.github.com/repos/a/b/actions/runs")!) == RateLimits.core)
    }

    private struct Viewer: Decodable, Sendable { let login: String }
    private struct ViewerData: Decodable, Sendable { let viewer: Viewer }

    private func client(_ token: String, limits: RateLimits) -> WorkClient {
        WorkClient(token: token, session: LimitStub.session, retryDelays: [], rateLimits: limits)
    }

    // REST runs out: GraphQL still goes out, and REST stops asking until the reset.
    @Test func exhaustedCoreDoesNotBlockGraphQL() async throws {
        let token = "core-\(UUID().uuidString)"
        let limits = RateLimits()
        LimitStub.reply(token, rest: .init(status: 403, headers: ["x-ratelimit-remaining": "0", "x-ratelimit-resource": "core",
                                                                  "x-ratelimit-reset": String(Int(Date.now.timeIntervalSince1970) + 600)]))
        let work = client(token, limits: limits)
        await #expect(throws: GitHubClient.ClientError.self) { let _: Viewer = try await work.rest("/user") }
        let data: ViewerData = try await work.graphQL("query { viewer { login } }")
        #expect(data.viewer.login == "mona")
        await #expect(throws: GitHubClient.ClientError.self) { let _: Viewer = try await work.rest("/user") }
        #expect(LimitStub.count(token, graphQL: false) == 1)  // the second REST call never left
        #expect(limits.resumesAt(RateLimits.core) != nil && limits.resumesAt(RateLimits.graphQL) == nil)
    }

    // GraphQL runs out (a 200 with RATE_LIMITED): REST still goes out.
    @Test func exhaustedGraphQLDoesNotBlockREST() async throws {
        let token = "graphql-\(UUID().uuidString)"
        let limits = RateLimits()
        LimitStub.reply(token, graphQL: .init(status: 200, headers: ["x-ratelimit-remaining": "0", "x-ratelimit-resource": "graphql",
                                                                     "x-ratelimit-reset": String(Int(Date.now.timeIntervalSince1970) + 600)],
                                              body: #"{"errors": [{"type": "RATE_LIMITED", "message": "API rate limit exceeded"}]}"#))
        let work = client(token, limits: limits)
        await #expect(throws: GitHubClient.ClientError.self) { let _: ViewerData = try await work.graphQL("query { viewer { login } }") }
        let viewer: Viewer = try await work.rest("/user")
        #expect(viewer.login == "mona")
        await #expect(throws: GitHubClient.ClientError.self) { let _: ViewerData = try await work.graphQL("query { viewer { login } }") }
        #expect(LimitStub.count(token, graphQL: true) == 1)
        #expect(limits.resumesAt(RateLimits.graphQL) != nil && limits.resumesAt(RateLimits.core) == nil)
    }

    // A secondary limit doesn't name a resource: it holds the API that hit it.
    @Test func unnamedSecondaryLimitHoldsThePathThatHitIt() async throws {
        let token = "secondary-\(UUID().uuidString)"
        let limits = RateLimits()
        LimitStub.reply(token, rest: .init(status: 403, headers: ["retry-after": "60"],
                                           body: #"{"message": "You have exceeded a secondary rate limit."}"#))
        let work = client(token, limits: limits)
        await #expect(throws: GitHubClient.ClientError.self) { let _: Viewer = try await work.rest("/user") }
        #expect(limits.resumesAt(RateLimits.core) != nil)
        let data: ViewerData = try await work.graphQL("query { viewer { login } }")
        #expect(data.viewer.login == "mona")
    }

    @Test func noteNamesThePausedAPI() throws {
        let rest = try #require(WorkStore.rateLimitNote([RateLimits.core: reset], now: now))
        #expect(rest.hasPrefix("GitHub REST rate limit, resuming at "))
        let graphQL = try #require(WorkStore.rateLimitNote([RateLimits.graphQL: reset], now: now))
        #expect(graphQL.hasPrefix("GitHub GraphQL rate limit, resuming at "))
        let both = try #require(WorkStore.rateLimitNote([RateLimits.core: reset, RateLimits.graphQL: now.addingTimeInterval(60)], now: now))
        #expect(both == GitHubClient.ClientError.rateLimited(until: reset).localizedDescription)
        #expect(WorkStore.rateLimitNote([RateLimits.core: now.addingTimeInterval(-1)], now: now) == nil)
    }
}

/// Answers GraphQL and REST requests per token: a configured reply, else a successful `viewer`/`user` for "mona".
private final class LimitStub: URLProtocol {
    struct Reply: Sendable {
        var status: Int
        var headers: [String: String] = [:]
        var body = "{}"
    }

    private static let replies = Mutex<[String: Reply]>([:])
    private static let counts = Mutex<[String: Int]>([:])

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LimitStub.self]
        return URLSession(configuration: configuration)
    }()

    static func reply(_ token: String, graphQL: Reply? = nil, rest: Reply? = nil) {
        replies.withLock {
            $0["bearer \(token)|graphql"] = graphQL
            $0["bearer \(token)|rest"] = rest
        }
    }

    static func count(_ token: String, graphQL: Bool) -> Int {
        counts.withLock { $0["bearer \(token)|\(graphQL ? "graphql" : "rest")"] ?? 0 }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let isGraphQL = request.url?.path == "/graphql"
        let key = "\(request.value(forHTTPHeaderField: "Authorization") ?? "")|\(isGraphQL ? "graphql" : "rest")"
        Self.counts.withLock { $0[key, default: 0] += 1 }
        let fallback = Reply(status: 200, body: isGraphQL ? #"{"data": {"viewer": {"login": "mona"}}}"# : #"{"login": "mona"}"#)
        let reply = Self.replies.withLock { $0[key] } ?? fallback
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

// MARK: - gh timing out for Contributions

/// Hands out queued resolutions and records whether gh was asked; never touches the Keychain or gh.
private final class FakeResolver: Sendable {
    private let state = Mutex<(queue: [TokenStore.Resolution], asked: [Bool])>(([], []))

    init(_ queue: [TokenStore.Resolution]) { state.withLock { $0.queue = queue } }

    var asked: [Bool] { state.withLock { $0.asked } }

    func resolve(askGH: Bool) -> TokenStore.Resolution {
        state.withLock { state in
            state.asked.append(askGH)
            // Like `TokenStore.resolve`: not asking gh counts as it not answering.
            guard askGH, !state.queue.isEmpty else { return .ghTimedOut }
            return state.queue.removeFirst()
        }
    }
}

/// Answers the contributions query for "mona".
private final class ContributionsStub: URLProtocol {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ContributionsStub.self]
        return URLSession(configuration: configuration)
    }()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let day = DayFormat.string(.now)
        let body = """
        {"data": {"account": {"login": "mona", "contributionsCollection": {"contributionCalendar": {"totalContributions": 3,
          "weeks": [{"contributionDays": [{"date": "\(day)", "contributionCount": 3, "contributionLevel": "FIRST_QUARTILE"}]}]}}}}}
        """
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor @Suite struct ContributionsGHTimeoutTests {
    private func store(_ resolver: FakeResolver) -> ContributionStore {
        ContributionStore(defaults: MemoryDefaults(), resolveToken: { resolver.resolve(askGH: $0) },
                          makeClient: { GitHubClient(token: $0, session: ContributionsStub.session, retryDelays: []) },
                          polls: false)
    }

    @Test func timeoutIsNotTheUsernamePrompt() async {
        let resolver = FakeResolver([.ghTimedOut])
        let store = store(resolver)
        await store.refresh()
        #expect(store.errorMessage == ContributionStore.ghTimedOutMessage)
        #expect(store.snapshot == nil && store.ghTimedOut)
    }

    @Test func timeoutKeepsWhatWasShown() async {
        let gh = ResolvedToken(token: "test-token", source: .ghCLI)
        let resolver = FakeResolver([.token(gh), .ghTimedOut, .token(gh)])
        let store = store(resolver)
        await store.refresh()
        #expect(store.snapshot?.login == "mona" && store.errorMessage == nil)

        await store.refresh()  // a Keychain prompt left open
        #expect(store.snapshot?.login == "mona")
        #expect(store.tokenSource == .ghCLI && store.dataSource == .api(.ghCLI))
        #expect(store.errorMessage == ContributionStore.ghTimedOutMessage)

        // The regular loop doesn't run gh again right away; a refresh (or opening the panel) does.
        await store.refresh(background: true)
        #expect(store.errorMessage == ContributionStore.ghTimedOutMessage)
        await store.refreshIfStale()
        #expect(resolver.asked == [true, true, false, true])
        #expect(store.errorMessage == nil && !store.ghTimedOut)
    }

    @Test func tokenReadWaitsForAKeychainPrompt() {
        #expect(GitHubCLI.tokenTimeout >= 60)
    }
}

// MARK: - gh status read outdated by `gh auth switch`

@Suite struct StatusReadOutcomeTests {
    private let mona = GitHubCLI.Status.signedIn(GitHubCLI.Account(path: "/x/gh", token: "t", login: "mona", scopes: ["repo"]))

    @Test func outdatedMismatchIsReadAgain() {
        // Contributions switched to lena while gh was being read: gh's answer may be from before the switch.
        #expect(WorkStore.statusReadOutcome(mona, contributionsLogin: "lena", loginChangedDuringRead: true) == .recheck)
        // Nothing changed meanwhile: a real mismatch.
        #expect(WorkStore.statusReadOutcome(mona, contributionsLogin: "lena", loginChangedDuringRead: false) == .apply)
    }

    @Test func answersThatAgreeAreUsed() {
        #expect(WorkStore.statusReadOutcome(mona, contributionsLogin: "Mona", loginChangedDuringRead: true) == .apply)
        #expect(WorkStore.statusReadOutcome(.signedOut(path: "/x/gh"), contributionsLogin: "lena", loginChangedDuringRead: true) == .apply)
        #expect(WorkStore.statusReadOutcome(.notInstalled, contributionsLogin: "lena", loginChangedDuringRead: true) == .apply)
    }
}
