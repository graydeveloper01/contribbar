import Foundation
import Testing
@testable import ContribBar

private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

private func deployment(_ environment: String, sha: String = "abc1234def", _ state: Deployment.State = .deployed,
                        created: TimeInterval = 3600, run: Int? = nil) -> Deployment {
    Deployment(environment: environment, sha: sha, createdAt: now.addingTimeInterval(-created), creator: "mona", state: state,
               statusAt: now.addingTimeInterval(-created + 5),
               logURL: run.map { URL(string: "https://github.com/a/b/actions/runs/\($0)/job/\($0 * 10)")! })
}

private func approval(_ environment: String, sha: String = "abc1234def", mine: Bool = true, since: TimeInterval = 600) -> PendingApproval {
    PendingApproval(environment: environment, runID: 7, runURL: URL(string: "https://github.com/a/b/actions/runs/7")!, sha: sha,
                    workflowFile: "release.yml", since: now.addingTimeInterval(-since), canApprove: mine)
}

private func environment(_ name: String, _ deployment: Deployment? = nil, approval: PendingApproval? = nil,
                         run: CIRun? = nil) -> DeployEnvironment {
    DeployEnvironment(repository: "a/b", name: name, deployment: deployment, approval: approval, run: run)
}

private func ciRun(_ id: Int, started: TimeInterval, typical: TimeInterval?) -> CIRun {
    CIRun(id: id, attempt: 1, repository: "a/b", workflowID: 1, workflowName: "CI", branch: "main", headSHA: "abc",
          state: .running, createdAt: now.addingTimeInterval(-started), startedAt: now.addingTimeInterval(-started),
          updatedAt: now, url: URL(string: "https://github.com/a/b/actions/runs/\(id)")!, typical: typical)
}

@Suite struct DeploymentTests {
    @Test func statusWinsOverDeploymentState() {
        #expect(Deployment.state(deployment: "ACTIVE", status: "SUCCESS") == .deployed)
        #expect(Deployment.state(deployment: "IN_PROGRESS", status: "IN_PROGRESS") == .inProgress)
        #expect(Deployment.state(deployment: "PENDING", status: nil) == .queued)
        #expect(Deployment.state(deployment: "WAITING", status: "WAITING") == .waiting)
        #expect(Deployment.state(deployment: "FAILURE", status: "ERROR") == .failed)
        #expect(Deployment.state(deployment: "INACTIVE", status: "INACTIVE") == .inactive)
        #expect(Deployment.state(deployment: "DESTROYED", status: nil) == .inactive)
        // A deployment the API calls ACTIVE is live whatever its last status says.
        #expect(Deployment.state(deployment: "ACTIVE", status: "INACTIVE") == .deployed)
    }

    @Test func latestPerEnvironment() {
        let list = [
            deployment("production", sha: "old", created: 7200),
            deployment("staging", sha: "s1", created: 600),
            deployment("production", sha: "new", created: 3600),
            deployment("production", sha: "older", created: 9000),
        ]
        let latest = Deployment.latestPerEnvironment(list)
        #expect(latest.map(\.environment) == ["production", "staging"])
        #expect(latest.first?.sha == "new")
    }

    @Test func runIDAndWorkflowFile() {
        #expect(Deployment.runID(from: URL(string: "https://github.com/a/b/actions/runs/123/job/456")) == 123)
        #expect(Deployment.runID(from: URL(string: "https://github.com/a/b/actions/runs/123")) == 123)
        #expect(Deployment.runID(from: URL(string: "https://github.com/a/b/runs/456")) == nil)  // a check run, not a workflow run
        #expect(Deployment.runID(from: URL(string: "https://vercel.com/acme/web/abc")) == nil)
        #expect(Deployment.workflowFile(".github/workflows/release.yml") == "release.yml")
        #expect(Deployment.workflowFile(".github/workflows/deploy.yml@refs/heads/main") == "deploy.yml")
        #expect(Deployment.workflowFile(nil) == nil)
    }
}

@Suite struct DeployEnvironmentTests {
    @Test func ordering() {
        let list = [
            environment("qa"),
            environment("preview", deployment("preview")),
            environment("staging", deployment("staging")),
            environment("demo", deployment("demo", .inProgress, created: 60)),
            environment("production", deployment("production")),
            environment("canary", deployment("canary")),
            environment("prod-eu", deployment("prod-eu", .waiting), approval: approval("prod-eu")),
        ]
        #expect(DeployEnvironment.sorted(list).map(\.name) == ["prod-eu", "demo", "production", "staging", "preview", "canary", "qa"])
    }

    @Test func approvals() {
        let mine = environment("production", deployment("production", .waiting), approval: approval("production"))
        #expect(mine.phase == .waitingForYou)
        let theirs = environment("production", deployment("production", .waiting), approval: approval("production", mine: false))
        #expect(theirs.phase == .waitingForApproval)
        // Approved since: the same commit is now deploying, so the approval we still hold is stale.
        let approved = environment("production", deployment("production", .inProgress, created: 60), approval: approval("production"))
        #expect(approved.phase == .inProgress)
        // A newer commit waits while an older one finished: still waiting.
        let next = environment("production", deployment("production", sha: "old", .deployed), approval: approval("production", sha: "new"))
        #expect(next.phase == .waitingForYou)
        #expect(next.sha == "new")

        let summary = DeploySummary.make([DeployRepo(repository: "a/b", environments: [mine, theirs])])
        #expect(summary.waitingForYou == 1)  // someone else's approval doesn't need you
    }

    @Test func waitingSinceUsesTheHeldDeployment() {
        let held = environment("production", deployment("production", .waiting, created: 900), approval: approval("production", since: 60))
        #expect(held.waitingSince == now.addingTimeInterval(-900))
    }

    @Test func pollingPace() {
        #expect(environment("s", deployment("s", .inProgress, created: 60)).keepsPollingFast(now: now))
        // In progress for hours: most likely stuck.
        #expect(!environment("s", deployment("s", .inProgress, created: 4 * 3600)).keepsPollingFast(now: now))
        // Nothing moves until someone approves.
        #expect(!environment("p", deployment("p", .waiting, created: 60), approval: approval("p")).keepsPollingFast(now: now))
        #expect(environment("q", deployment("q", .queued, created: 120)).keepsPollingFast(now: now))
        #expect(!environment("q", deployment("q", .queued, created: 3600)).keepsPollingFast(now: now))
        #expect(!environment("d", deployment("d")).keepsPollingFast(now: now))
    }

    @Test func clickTarget() {
        let waiting = environment("p", deployment("p", .waiting, run: 9), approval: approval("p"))
        #expect(waiting.url.absoluteString == "https://github.com/a/b/actions/runs/7")
        #expect(environment("p", deployment("p", run: 9)).url.absoluteString == "https://github.com/a/b/actions/runs/9/job/90")
        #expect(environment("p", deployment("p")).url.absoluteString == "https://github.com/a/b/deployments")
    }
}

@Suite struct DeploySummaryTests {
    @Test func subtitle() {
        let waiting = environment("production", deployment("production", .waiting), approval: approval("production"))
        let running = environment("staging", deployment("staging", .inProgress, created: 60))
        let done = environment("preview", deployment("preview"))
        let repos = [DeployRepo(repository: "b/web", environments: [waiting, done]), DeployRepo(repository: "a/api", environments: [running])]
        let summary = DeploySummary.make(repos)
        #expect(summary.subtitle == "1 deploy waiting for your approval · 1 in progress")
        #expect(summary.repos.map(\.repository) == ["a/api", "b/web"])
        #expect(DeploySummary.make([DeployRepo(repository: "a/api", environments: [running])]).subtitle == "1 deploy in progress")
        #expect(DeploySummary.make(repos, repository: "b/web").repos.count == 1)
        let quiet = DeploySummary.make([DeployRepo(repository: "a/b", environments: [done]), DeployRepo(repository: "a/c", environments: [done])])
        #expect(quiet.subtitle == "2 environments in 2 repos")
        #expect(DeploySummary.make([DeployRepo(repository: "a/b", environments: [done])]).subtitle == "1 environment in 1 repo")
    }

    @Test func drift() {
        #expect(DeployDrift.text(0, branch: "main") == "Up to date with main")
        #expect(DeployDrift.text(1, branch: "main") == "main is 1 commit ahead")
        #expect(DeployDrift.text(6, branch: "trunk") == "trunk is 6 commits ahead")
        #expect(DeployDrift.hollowDots(3) == 3 && !DeployDrift.overflows(3))
        #expect(DeployDrift.hollowDots(6) == 6 && !DeployDrift.overflows(6))
        #expect(DeployDrift.hollowDots(40) == 6 && DeployDrift.overflows(40))
    }
}

@Suite struct DeployMenuBarTests {
    @Test func deployJoinsTheCountdownOnce() {
        let deployRun = ciRun(951, started: 80, typical: 120)
        let staging = environment("staging", deployment("staging", .inProgress, created: 85, run: 951), run: deployRun)
        let waiting = environment("production", deployment("production", .waiting, created: 60), approval: approval("production"))
        // The deploy's run is also in CI's list (a chosen repo's default branch): it counts as the deploy only.
        let flights = DeployEnvironment.inFlight(ciRuns: [deployRun, ciRun(1, started: 192, typical: 245)],
                                                 environments: [staging, waiting], now: now)
        #expect(flights.count == 2)
        #expect(flights.filter { $0.kind == .deploy }.map(\.environment) == ["staging"])

        let state = WorkMenuBarState.make(yours: [], inFlight: flights, needsYou: 1, approvals: 1, finished: [:], now: now)
        #expect(state.countdown?.kind == .deploy)
        #expect(state.countdown?.text == "0:40")
        #expect(state.others == 1)
        #expect(state.needsYou == 2)
        #expect(state.summary == "0 open pull requests (deploy to staging, about 40 seconds left). 1 more run in progress. 1 waiting on you. 1 deploy waiting for your approval.")
    }

    @Test func ciFinishingFirstMakesTheDeployThePlusOne() {
        let deploy = environment("staging", deployment("staging", .inProgress, created: 60, run: 5), run: ciRun(5, started: 10, typical: 300))
        let flights = DeployEnvironment.inFlight(ciRuns: [ciRun(1, started: 192, typical: 245)], environments: [deploy], now: now)
        let state = WorkMenuBarState.make(yours: [], inFlight: flights, needsYou: 0, finished: [:], now: now)
        #expect(state.countdown?.kind == .ci)
        #expect(state.others == 1)
    }

    @Test func deployWithoutHistoryOrRunStillCounts() {
        // An external deploy (no Actions run): no estimate, so it's a "+1" rather than a countdown.
        let flights = DeployEnvironment.inFlight(ciRuns: [], environments: [environment("x", deployment("x", .inProgress, created: 60))], now: now)
        let state = WorkMenuBarState.make(yours: [], inFlight: flights, needsYou: 0, finished: [:], now: now)
        #expect(state.countdown == nil && state.others == 1)
    }

    @Test func approvalsOnlyLight() {
        #expect(ContributionsGlyph.make(yours: [], reviews: 1, liveRuns: false, now: now) == .needsYou)
    }
}

@Suite struct DeployDecodingTests {
    @Test func queryUsesVariablesAndAliases() {
        let query = WorkClient.deploymentsQuery(repoCount: 2)
        #expect(query.contains("query($o0: String!, $n0: String!, $o1: String!, $n1: String!)"))
        #expect(query.contains("r1: repository(owner: $o1, name: $n1) { ...Deploys }"))
        #expect(query.contains("orderBy: {field: CREATED_AT, direction: DESC}"))
    }

    @Test func partialResponse() throws {
        let json = """
        {"data": {
          "r0": {"defaultBranchRef": {"name": "main", "target": {"oid": "head1"}},
                 "deployments": {"nodes": [
                   {"environment": "production", "commitOid": "abc", "createdAt": "2026-11-29T10:00:00Z", "creator": {"login": "mona"},
                    "state": "ACTIVE", "latestStatus": {"state": "SUCCESS", "createdAt": "2026-11-29T10:02:00Z",
                    "logUrl": "https://github.com/a/api/actions/runs/5/job/6"}},
                   {"environment": "staging", "commitOid": "def", "createdAt": "2026-11-29T11:00:00Z", "creator": null,
                    "state": "PENDING", "latestStatus": {"state": "IN_PROGRESS", "createdAt": "2026-11-29T11:00:05Z", "logUrl": ""}},
                   {"environment": null, "commitOid": "x", "createdAt": "2026-11-29T09:00:00Z", "creator": null, "state": "ACTIVE", "latestStatus": null},
                   null
                 ]}},
          "r1": null,
          "r2": null
        },
        "errors": [
          {"message": "Resource protected by organization SAML enforcement.", "path": ["r1"], "type": "FORBIDDEN"},
          {"message": "Could not resolve to a Repository with the name 'a/gone'.", "path": ["r2"], "type": "NOT_FOUND"}
        ]}
        """
        let fetch = try WorkClient.deployments(json: Data(json.utf8), repos: ["a/api", "a/saml", "a/gone"])
        let api = try #require(fetch.repos["a/api"])
        #expect(api.defaultBranch == "main" && api.headSHA == "head1")
        #expect(api.deployments.map(\.environment) == ["production", "staging"])
        #expect(api.deployments[0].state == .deployed && api.deployments[0].runID == 5)
        #expect(api.deployments[1].state == .inProgress && api.deployments[1].logURL == nil)
        #expect(fetch.repos["a/saml"] == nil && fetch.repos["a/gone"] == nil)  // kept from before by the store
        #expect(fetch.errors == ["Resource protected by organization SAML enforcement."])
    }
}
