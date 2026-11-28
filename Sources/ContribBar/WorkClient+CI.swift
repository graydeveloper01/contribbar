import Foundation

/// Workflow runs, jobs, typical durations and the repo list, for the CI tab and the chosen-repos picker.
extension WorkClient {
    // MARK: Runs

    /// Runs on one PR's head commit.
    func runs(repository: String, headSHA: String, pullRequest: Int) async throws -> [CIRun] {
        let page: RunsPage = try await rest("/repos/\(repository)/actions/runs", query: ["head_sha": headSHA, "per_page": "20"])
        return page.workflowRuns.compactMap { $0.run(pullRequest: pullRequest) }
    }

    /// Recent runs on a repo's default branch.
    func runs(repository: String, branch: String) async throws -> [CIRun] {
        let page: RunsPage = try await rest("/repos/\(repository)/actions/runs", query: ["branch": branch, "per_page": "20"])
        return page.workflowRuns.compactMap { $0.run(pullRequest: nil) }
    }

    func jobs(repository: String, runID: Int) async throws -> [CIJob] {
        let page: JobsPage = try await rest("/repos/\(repository)/actions/runs/\(runID)/jobs", query: ["per_page": "50"])
        return page.jobs
    }

    /// Median duration of the workflow's last 10 successful runs; nil without any.
    func typicalDuration(_ workflow: WorkflowKey) async throws -> TimeInterval? {
        let page: RunsPage = try await rest(
            "/repos/\(workflow.repository)/actions/workflows/\(workflow.workflowID)/runs",
            query: ["status": "success", "per_page": "10"]
        )
        return RunEstimate.typical(page.workflowRuns.compactMap { run in
            run.runStartedAt.map { (startedAt: $0, updatedAt: run.updatedAt) }
        })
    }

    // MARK: Repos

    /// `ownerAffiliations` defaults to `[OWNER, COLLABORATOR]` and filters on top of `affiliations`, so without it
    /// repos owned by your organizations are dropped even though you're a member.
    static let reposQuery = """
    query($after: String) {
      viewer {
        repositories(first: 100, after: $after, orderBy: {field: PUSHED_AT, direction: DESC},
                     affiliations: [OWNER, COLLABORATOR, ORGANIZATION_MEMBER],
                     ownerAffiliations: [OWNER, COLLABORATOR, ORGANIZATION_MEMBER], isArchived: false) {
          totalCount
          pageInfo { hasNextPage endCursor }
          nodes {
            nameWithOwner pushedAt
            defaultBranchRef { name }
            object(expression: "HEAD:.github/workflows") { ... on Tree { entries { name } } }
            deployments { totalCount }
          }
        }
      }
    }
    """

    /// Your non-archived repos (yours, ones you collaborate on, your organizations'), most recently pushed first,
    /// up to `maxPages` × 100.
    func repositories(maxPages: Int = 5, now: Date = .now) async throws -> RepoList {
        var repos: [RepoInfo] = []
        var cursor: String?
        var total = 0
        for _ in 0..<maxPages {
            let data: ReposData = try await graphQL(Self.reposQuery, variables: cursor.map { ["after": $0] } ?? [:])
            let connection = data.viewer.repositories
            total = connection.totalCount
            repos += connection.nodes.compactMap { $0.value?.info }
            guard connection.pageInfo.hasNextPage, let next = connection.pageInfo.endCursor else { break }
            cursor = next
        }
        return RepoList(repos: repos, totalCount: max(total, repos.count), fetchedAt: now)
    }
}

// MARK: - Payloads

struct RunsPage: Decodable, Sendable {
    let workflowRuns: [RunPayload]
    enum CodingKeys: String, CodingKey { case workflowRuns = "workflow_runs" }
}

struct RunPayload: Decodable, Sendable {
    struct Repository: Decodable, Sendable {
        let fullName: String
        enum CodingKeys: String, CodingKey { case fullName = "full_name" }
    }

    let id: Int
    let name: String?
    let runAttempt: Int?
    let workflowId: Int
    let headBranch: String?
    let headSha: String
    let status: String?
    let conclusion: String?
    let createdAt: Date
    let runStartedAt: Date?
    let updatedAt: Date
    let htmlUrl: URL
    let repository: Repository
    let path: String?

    enum CodingKeys: String, CodingKey {
        case id, name, status, conclusion, repository, path
        case runAttempt = "run_attempt"
        case workflowId = "workflow_id"
        case headBranch = "head_branch"
        case headSha = "head_sha"
        case createdAt = "created_at"
        case runStartedAt = "run_started_at"
        case updatedAt = "updated_at"
        case htmlUrl = "html_url"
    }

    func run(pullRequest: Int?) -> CIRun? {
        guard let status else { return nil }
        return CIRun(
            id: id,
            attempt: runAttempt ?? 1,
            repository: repository.fullName,
            workflowID: workflowId,
            workflowName: name ?? "Workflow",
            branch: headBranch,
            headSHA: headSha,
            state: CIRun.state(status: status, conclusion: conclusion),
            createdAt: createdAt,
            startedAt: runStartedAt ?? createdAt,
            updatedAt: updatedAt,
            url: htmlUrl,
            pullRequest: pullRequest,
            workflowPath: path
        )
    }
}

private struct JobsPage: Decodable, Sendable {
    let jobs: [CIJob]
}

private struct ReposData: Decodable, Sendable {
    struct Viewer: Decodable, Sendable { let repositories: Connection }
    struct Connection: Decodable, Sendable {
        struct PageInfo: Decodable, Sendable {
            let hasNextPage: Bool
            let endCursor: String?
        }
        let totalCount: Int
        let pageInfo: PageInfo
        let nodes: [Lossy<RepoNode>]
    }

    let viewer: Viewer
}

private struct RepoNode: Decodable, Sendable {
    struct Branch: Decodable, Sendable { let name: String }
    struct Tree: Decodable, Sendable {
        struct Entry: Decodable, Sendable { let name: String }
        let entries: [Entry]?
    }
    struct Count: Decodable, Sendable { let totalCount: Int }

    let nameWithOwner: String
    let pushedAt: Date?
    let defaultBranchRef: Branch?
    /// A Tree when `.github/workflows` exists; an empty object for other git object types; null when missing.
    let object: Tree?
    let deployments: Count?

    var info: RepoInfo {
        let workflows = (object?.entries ?? []).contains { $0.name.hasSuffix(".yml") || $0.name.hasSuffix(".yaml") }
        return RepoInfo(
            nameWithOwner: nameWithOwner,
            pushedAt: pushedAt,
            defaultBranch: defaultBranchRef?.name,
            hasWorkflows: workflows,
            hasDeployments: (deployments?.totalCount ?? 0) > 0
        )
    }
}
