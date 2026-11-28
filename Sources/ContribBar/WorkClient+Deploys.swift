import Foundation

/// Deployments, drift, deploy runs and pending approvals, for the Deploys tab.
extension WorkClient {
    /// One repo's recent deployments and where its default branch is.
    struct RepoDeployments: Equatable, Sendable {
        var defaultBranch: String?
        var headSHA: String?
        var deployments: [Deployment]
    }

    struct DeploysFetch: Sendable {
        /// By the repo name as asked for. Repos that errored (or no longer resolve) are missing.
        var repos: [String: RepoDeployments]
        /// Errors other than "not found", which the caller reports while keeping its last data for those repos.
        var errors: [String] = []
    }

    // MARK: GraphQL

    /// One request for every repo: an alias per repo sharing a fragment, names passed as variables.
    static func deploymentsQuery(repoCount: Int) -> String {
        let variables = (0..<repoCount).map { "$o\($0): String!, $n\($0): String!" }.joined(separator: ", ")
        let aliases = (0..<repoCount).map { "  r\($0): repository(owner: $o\($0), name: $n\($0)) { ...Deploys }" }
        return """
        query(\(variables)) {
        \(aliases.joined(separator: "\n"))
        }
        fragment Deploys on Repository {
          defaultBranchRef { name target { oid } }
          deployments(first: 30, orderBy: {field: CREATED_AT, direction: DESC}) {
            nodes { environment commitOid createdAt creator { login } state latestStatus { state createdAt logUrl } }
          }
        }
        """
    }

    func deployments(_ repos: [String]) async throws -> DeploysFetch {
        guard !repos.isEmpty else { return DeploysFetch(repos: [:]) }
        var variables: [String: String] = [:]
        for (index, repo) in repos.enumerated() {
            let parts = repo.split(separator: "/", maxSplits: 1).map(String.init)
            variables["o\(index)"] = parts.first ?? repo
            variables["n\(index)"] = parts.count > 1 ? parts[1] : repo
        }
        let response: GraphQLResult<[String: Lossy<DeployRepoNode>]> =
            try await graphQLResult(Self.deploymentsQuery(repoCount: repos.count), variables: variables)
        return Self.deployments(response, repos: repos)
    }

    /// The same, from a response body (for tests).
    static func deployments(json: Data, repos: [String]) throws -> DeploysFetch {
        try deployments(decodeGraphQL(json), repos: repos)
    }

    private static func deployments(_ response: GraphQLResult<[String: Lossy<DeployRepoNode>]>, repos: [String]) -> DeploysFetch {
        var result: [String: RepoDeployments] = [:]
        for (index, repo) in repos.enumerated() {
            // Null (SAML, a timeout) or a connection that errored: the caller keeps what it had.
            guard let node = response.data["r\(index)"]?.value, let connection = node.deployments else { continue }
            result[repo] = RepoDeployments(
                defaultBranch: node.defaultBranchRef?.name,
                headSHA: node.defaultBranchRef?.target?.oid,
                deployments: connection.nodes.compactMap { $0.value?.deployment }
            )
        }
        // A chosen repo that was deleted or renamed has nothing to deploy; that's not worth a warning every poll.
        let errors = response.errors.filter { $0.type != "NOT_FOUND" }.map(\.message)
        return DeploysFetch(repos: result, errors: errors)
    }

    // MARK: REST

    /// How many commits `head` has that `base` doesn't. Commits are paged, so `per_page=1` keeps the body small.
    func aheadBy(repository: String, base: String, head: String) async throws -> Int {
        let compare: ComparePayload = try await rest("/repos/\(repository)/compare/\(base)...\(head)", query: ["per_page": "1"])
        return compare.aheadBy
    }

    func run(repository: String, id: Int) async throws -> CIRun? {
        let payload: RunPayload = try await rest("/repos/\(repository)/actions/runs/\(id)")
        return payload.run(pullRequest: nil)
    }

    /// Environments held for review on the repo's waiting runs (at most `maxRuns` of them).
    func pendingApprovals(repository: String, maxRuns: Int = 5) async throws -> [PendingApproval] {
        let page: RunsPage = try await rest("/repos/\(repository)/actions/runs", query: ["status": "waiting", "per_page": "10"])
        var approvals: [PendingApproval] = []
        for run in page.workflowRuns.prefix(maxRuns) {
            let pending: [PendingDeploymentPayload] = try await rest("/repos/\(repository)/actions/runs/\(run.id)/pending_deployments")
            approvals += pending.compactMap { $0.approval(run: run) }
        }
        return approvals
    }
}

// MARK: - Payloads

private struct DeployRepoNode: Decodable, Sendable {
    struct Branch: Decodable, Sendable {
        struct Target: Decodable, Sendable { let oid: String? }
        let name: String
        let target: Target?
    }
    struct Connection: Decodable, Sendable { let nodes: [Lossy<Node>] }
    struct Node: Decodable, Sendable {
        struct Actor: Decodable, Sendable { let login: String }
        struct Status: Decodable, Sendable {
            let state: String
            let createdAt: Date?
            /// A string, not a URL: an empty one mustn't drop the whole deployment.
            let logUrl: String?
        }
        let environment: String?
        let commitOid: String
        let createdAt: Date
        let creator: Actor?
        let state: String?
        let latestStatus: Status?

        var deployment: Deployment? {
            guard let environment, !environment.isEmpty else { return nil }
            return Deployment(
                environment: environment,
                sha: commitOid,
                createdAt: createdAt,
                creator: creator?.login,
                state: Deployment.state(deployment: state, status: latestStatus?.state),
                statusAt: latestStatus?.createdAt,
                logURL: latestStatus?.logUrl.flatMap { $0.isEmpty ? nil : URL(string: $0) }
            )
        }
    }

    let defaultBranchRef: Branch?
    /// nil when it errored.
    let deployments: Connection?
}

private struct ComparePayload: Decodable, Sendable {
    let aheadBy: Int
    enum CodingKeys: String, CodingKey { case aheadBy = "ahead_by" }
}

private struct PendingDeploymentPayload: Decodable, Sendable {
    struct Environment: Decodable, Sendable { let name: String? }
    struct Reviewer: Decodable, Sendable {
        struct Who: Decodable, Sendable {
            let login: String?
            let slug: String?
        }
        let type: String?
        let reviewer: Who?
    }

    let environment: Environment
    let currentUserCanApprove: Bool
    let reviewers: [Reviewer]?

    enum CodingKeys: String, CodingKey {
        case environment, reviewers
        case currentUserCanApprove = "current_user_can_approve"
    }

    func approval(run: RunPayload) -> PendingApproval? {
        guard let name = environment.name else { return nil }
        let owner = run.repository.fullName.split(separator: "/").first.map(String.init) ?? ""
        return PendingApproval(
            environment: name,
            runID: run.id,
            runURL: run.htmlUrl,
            sha: run.headSha,
            workflowFile: Deployment.workflowFile(run.path),
            since: run.updatedAt,
            canApprove: currentUserCanApprove,
            reviewers: (reviewers ?? []).compactMap { entry in
                if let login = entry.reviewer?.login { return "@\(login)" }
                return entry.reviewer?.slug.map { "\(owner)/\($0)" }
            }
        )
    }
}
