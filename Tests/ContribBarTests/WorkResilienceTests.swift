import Darwin
import Foundation
import Testing
@testable import ContribBar

private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

// MARK: - gh

@Suite struct GitHubCLITests {
    @Test func tokenIsForGitHubDotComOnly() {
        // Without --hostname, gh answers for its default host, which can be a GitHub Enterprise server.
        #expect(GitHubCLI.tokenArguments == ["auth", "token", "--hostname", "github.com"])
    }

    @Test func timeoutIsNotSignedOut() {
        #expect(WorkAvailability.resolve(.timedOut(path: "/x/gh"), contributionsLogin: nil) == .checking)
        #expect(WorkAvailability.resolve(.timedOut(path: "/x/gh"), contributionsLogin: "mona") == .checking)
    }

    @Test func tokenReadNeverPrintsTheToken() {
        #expect(!String(describing: GitHubCLI.TokenRead.token("gho_secret")).contains("gho_secret"))
    }

    @Test func runOutputAndExitStatus() {
        #expect(GitHubCLI.run("/bin/sh", ["-c", "echo ' hi '"], timeout: 5) == .output("hi"))
        #expect(GitHubCLI.run("/bin/sh", ["-c", "echo partial; exit 3"], timeout: 5) == .failed)
        #expect(GitHubCLI.run("/nonexistent/gh", [], timeout: 5) == .failed)
    }

    @Test func timeoutKillsTheWholeProcessGroup() throws {
        let pidFile = FileManager.default.temporaryDirectory.appending(path: "contribbar-run-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let started = Date.now
        // A grandchild that would hold stdout open (and outlive its parent) if only the child were killed.
        let result = GitHubCLI.run("/bin/sh", ["-c", "sleep 30 & echo $! > '\(pidFile.path)'; wait"], timeout: 0.5)
        #expect(result == .timedOut)
        #expect(Date.now.timeIntervalSince(started) < 3)
        let grandchild = try #require(pid_t(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        var alive = true
        for _ in 0..<50 where alive {  // it's killed at once, but reaped by launchd
            alive = kill(grandchild, 0) == 0
            if alive { usleep(20_000) }
        }
        #expect(!alive)
    }

    @Test func exitedChildDoesNotWaitForAStragglerHoldingStdout() {
        let started = Date.now
        #expect(GitHubCLI.run("/bin/sh", ["-c", "(sleep 30 &); echo done"], timeout: 10) == .output("done"))
        #expect(Date.now.timeIntervalSince(started) < 3)
    }
}

// MARK: - Account mismatch

@Suite struct MismatchReasonTests {
    @Test func namesTheActualCause() {
        let typed = WorkAvailability.mismatchReason(ghLogin: "mona", username: "torvalds", tokenSource: .ghCLI)
        #expect(typed.contains("@mona"))
        #expect(typed.contains("Clear the username"))
        let keychain = WorkAvailability.mismatchReason(ghLogin: "mona", username: nil, tokenSource: .keychain)
        #expect(keychain.contains("Remove the saved token"))
        let switched = WorkAvailability.mismatchReason(ghLogin: "mona", username: nil, tokenSource: .ghCLI)
        #expect(switched.contains("account just changed"))
        #expect(!switched.contains("saved token"))
    }
}

// MARK: - Network

@Suite struct OfflineRetryTests {
    @Test func offlineErrors() {
        #expect(GitHubClient.isOffline(URLError(.notConnectedToInternet)))
        #expect(GitHubClient.isOffline(URLError(.networkConnectionLost)))
        #expect(GitHubClient.isOffline(URLError(.dataNotAllowed)))
        #expect(!GitHubClient.isOffline(URLError(.badServerResponse)))
        #expect(!GitHubClient.isOffline(GitHubClient.ClientError.unauthorized))
        #expect(GitHubClient.isTransient(URLError(.notConnectedToInternet)))
    }

    @Test func backsOff() {
        let delays = (0..<8).map { GitHubClient.offlineRetryDelay(attempt: $0) }
        #expect(delays == [10, 20, 40, 80, 160, 300, 300, 300].map { Duration.seconds($0) })
    }

    @Test func workUnauthorizedMessage() {
        #expect(WorkStore.message(for: GitHubClient.ClientError.unauthorized).contains("gh auth login"))
        #expect(!WorkStore.message(for: GitHubClient.ClientError.unauthorized).contains("Settings"))
    }
}

// MARK: - Review requests

@Suite struct ReviewRequestTimeTests {
    typealias R = ReviewRequests
    private func event(_ minutesAgo: Double, _ reviewer: R.Reviewer?) -> R.Event {
        R.Event(at: now.addingTimeInterval(-minutesAgo * 60), reviewer: reviewer)
    }
    private func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }

    @Test func yourOwnRequestWins() {
        let events = [event(300, .team("acme/web")), event(100, .user("mona")), event(10, .user("lena"))]
        #expect(R.requestedAt(events: events, pending: nil, viewer: "Mona") == ago(100))
    }

    @Test func teamRequestMatchesStillRequestedTeams() {
        // Requested from acme/web 5h ago, someone else 10m ago: "requested 5h ago", not 10m.
        let events = [event(300, .team("acme/web")), event(10, .user("lena"))]
        #expect(R.requestedAt(events: events, pending: [.team("acme/web"), .user("lena")], viewer: "mona") == ago(300))
        // A team that's no longer requested doesn't count; the still-requested one's latest request does.
        let more = [event(500, .team("acme/old")), event(300, .team("acme/web")), event(200, .team("acme/web"))]
        #expect(R.requestedAt(events: more, pending: [.team("acme/web")], viewer: "mona") == ago(200))
    }

    @Test func otherwiseEarliestPendingNotLatest() {
        // Nothing matches a team (or the reviewer is hidden): the earliest still-pending request.
        let events = [event(400, .user("old")), event(300, .user("lena")), event(10, .user("kim"))]
        #expect(R.requestedAt(events: events, pending: [.user("lena"), .user("kim")], viewer: "mona") == ago(300))
        #expect(R.requestedAt(events: [event(90, nil), event(5, nil)], pending: nil, viewer: "mona") == ago(90))
        #expect(R.requestedAt(events: [], pending: nil, viewer: "mona") == nil)
    }
}

// MARK: - Partial GraphQL results

@Suite struct PartialResultTests {
    private func node(_ number: Int, checks: String = #""commits": {"nodes": [{"commit": {"statusCheckRollup": {"state": "FAILURE", "contexts": {"totalCount": 1, "nodes": [{"__typename": "CheckRun", "name": "test", "status": "COMPLETED", "conclusion": "FAILURE"}]}}}}]}"#) -> String {
        """
        {"number": \(number), "title": "PR \(number)", "url": "https://github.com/a/b/pull/\(number)", "isDraft": false,
         "createdAt": "2026-01-01T00:00:00Z", "updatedAt": "2026-01-02T00:00:00Z", "repository": {"nameWithOwner": "a/b"},
         "author": {"login": "mona"}, "reviewDecision": null, "mergeable": "MERGEABLE", "additions": 1, "deletions": 1,
         \(checks)}
        """
    }

    private func body(authored: String, assigned: String = #"{"nodes": []}"#, errors: String = "") -> Data {
        Data("""
        {"data": {"viewer": {"login": "mona"}, "authored": \(authored), "assigned": \(assigned),
                  "direct": {"nodes": []}, "requested": {"nodes": []}}
         \(errors.isEmpty ? "" : ", \"errors\": \(errors)")}
        """.utf8)
    }

    private var previous: PullRequestLists {
        get throws {
            try WorkClient.pullRequests(json: body(authored: #"{"nodes": [\#(node(1)), \#(node(2))]}"#), includeInvolved: false).lists
        }
    }

    @Test func cleanResponse() throws {
        let result = try WorkClient.pullRequests(json: body(authored: #"{"nodes": [\#(node(1))]}"#), includeInvolved: false)
        #expect(result.lists.authored.map(\.number) == [1])
        #expect(result.lists.authored[0].ci == .failed)
        #expect(result.errors.isEmpty && result.droppedNodes == 0)
    }

    @Test func nullSearchKeepsPreviousList() throws {
        let result = try WorkClient.pullRequests(
            json: body(authored: "null", errors: #"[{"message": "timeout", "path": ["authored"]}]"#),
            includeInvolved: false, previous: previous)
        #expect(result.lists.authored.map(\.number) == [1, 2])
        #expect(result.errors == ["timeout"])
    }

    @Test func allNodesNulledKeepsPreviousList() throws {
        let errors = #"[{"message": "SAML", "path": ["authored", "nodes", 0]}, {"message": "SAML", "path": ["authored", "nodes", 1]}]"#
        let result = try WorkClient.pullRequests(json: body(authored: #"{"nodes": [null, null]}"#, errors: errors),
                                                 includeInvolved: false, previous: previous)
        #expect(result.lists.authored.map(\.number) == [1, 2])
        #expect(result.droppedNodes == 2)
    }

    @Test func someNodesNulledShowTheRest() throws {
        let errors = #"[{"message": "SAML", "path": ["authored", "nodes", 0]}]"#
        let result = try WorkClient.pullRequests(json: body(authored: #"{"nodes": [null, \#(node(2))]}"#, errors: errors),
                                                 includeInvolved: false, previous: previous)
        #expect(result.lists.authored.map(\.number) == [2])
        #expect(result.droppedNodes == 1)
    }

    @Test func erroredChecksKeepPreviousChecks() throws {
        // statusCheckRollup is nullable, so an error there looks like "no checks" unless its path is read.
        let nulledRollup = #""commits": {"nodes": [{"commit": {"statusCheckRollup": null}}]}"#
        let errors = #"[{"message": "timeout", "path": ["authored", "nodes", 0, "commits", "nodes", 0, "commit", "statusCheckRollup"]}]"#
        let result = try WorkClient.pullRequests(json: body(authored: #"{"nodes": [\#(node(1, checks: nulledRollup))]}"#, errors: errors),
                                                 includeInvolved: false, previous: previous)
        #expect(result.lists.authored[0].ci == .failed)
        #expect(result.lists.authored[0].checks.map(\.name) == ["test"])
        // The same null without an error really is "no checks".
        let clean = try WorkClient.pullRequests(json: body(authored: #"{"nodes": [\#(node(1, checks: nulledRollup))]}"#),
                                                includeInvolved: false, previous: previous)
        #expect(clean.lists.authored[0].ci == .none)
    }

    @Test func nulledCommitsKeepThePullRequest() throws {
        let errors = #"[{"message": "timeout", "path": ["authored", "nodes", 0, "commits"]}]"#
        let result = try WorkClient.pullRequests(json: body(authored: #"{"nodes": [\#(node(1, checks: #""commits": null"#))]}"#, errors: errors),
                                                 includeInvolved: false, previous: previous)
        #expect(result.lists.authored.map(\.number) == [1])
        #expect(result.lists.authored[0].ci == .failed)
    }

    @Test func teamRequestTime() throws {
        let requests = """
        "commits": {"nodes": []},
        "reviewRequests": {"nodes": [{"requestedReviewer": {"__typename": "Team", "combinedSlug": "acme/web"}},
                                     {"requestedReviewer": {"__typename": "User", "login": "lena"}}]},
        "timelineItems": {"nodes": [
          {"createdAt": "2026-01-01T10:00:00Z", "requestedReviewer": {"__typename": "Team", "combinedSlug": "acme/web"}},
          {"createdAt": "2026-01-01T15:00:00Z", "requestedReviewer": {"__typename": "User", "login": "lena"}}]}
        """
        let json = Data("""
        {"data": {"viewer": {"login": "mona"}, "authored": {"nodes": []}, "assigned": {"nodes": []},
                  "direct": {"nodes": []}, "requested": {"nodes": [\(node(7, checks: requests))]}}}
        """.utf8)
        let result = try WorkClient.pullRequests(json: json, includeInvolved: false)
        #expect(result.lists.allReviewRequests[0].reviewRequestedAt == ISO8601DateFormatter().date(from: "2026-01-01T10:00:00Z"))
    }

    @Test func requestFragmentsOnlyOnRequestSearches() {
        let query = WorkClient.pullRequestsQuery(includeInvolved: true)
        #expect(query.contains(#"direct: search(type: ISSUE, first: 50, query: "is:open is:pr archived:false user-review-requested:@me sort:updated-desc") { nodes { ...PR ...Requests } }"#))
        #expect(query.contains(#"authored: search(type: ISSUE, first: 50, query: "is:open is:pr archived:false author:@me") { nodes { ...PR } }"#))
        #expect(query.contains("... on Team { combinedSlug }"))
    }
}

@Suite struct QueuedTests {
    @Test func queuedMeansRunningWithNothingExecuting() {
        func pr(_ checks: [PRCheck]) -> PullRequest {
            PullRequest(number: 1, title: "t", url: URL(string: "https://github.com/a/b/pull/1")!, isDraft: false,
                        createdAt: now, updatedAt: now, repository: "a/b", author: "me", reviewDecision: nil,
                        mergeable: .mergeable, additions: 0, deletions: 0, checks: checks, checkCount: checks.count,
                        rollupState: nil, reviewRequestedAt: nil)
        }
        let queued = PRCheck(name: "q", state: .running, url: nil, startedAt: nil, completedAt: nil)
        let live = PRCheck(name: "l", state: .running, url: nil, startedAt: now.addingTimeInterval(-30), completedAt: nil, isInProgress: true)
        #expect(pr([queued]).isQueued(now: now))
        #expect(!pr([queued, live]).isQueued(now: now))
        #expect(!pr([]).isQueued(now: now))
    }
}
