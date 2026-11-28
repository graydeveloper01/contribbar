import Foundation

/// Deployments, drift, deploy runs and pending approvals, for the Deploys tab.
extension WorkClient {
    /// One repo's recent deployments and where its default branch is.
    struct RepoDeployments: Equatable, Sendable {
        var defaultBranch: String?
        var headSHA: String?
        /// The newest deployments across environments, plus the latest of each environment those missed.
        var deployments: [Deployment]
        /// Some environment's latest deployment couldn't be looked up: the caller keeps the last one it saw.
        var environmentsIncomplete = false
    }

    struct DeploysFetch: Sendable {
        /// By the repo name as asked for. Repos that errored (or no longer resolve) are missing.
        var repos: [String: RepoDeployments]
        /// Errors other than "not found", which the caller reports while keeping its last data for those repos.
        var errors: [String] = []
        /// Environments with no deployment among a repo's newest: a busy staging can push production out of them.
        var missing: [String: [String]] = [:]
    }

    /// Environment lookups the second request makes, in all (one `first: 1` alias each).
    static let latestDeploymentsLimit = 50

    // MARK: GraphQL

    private static let deploymentFields = "environment commitOid createdAt creator { login } state latestStatus { state createdAt logUrl }"

    /// The first request, for every repo: an alias per repo sharing a fragment, names passed as variables. It costs
    /// one point: two connections per repo, far below GitHub's 100 per point.
    static func deploymentsQuery(repoCount: Int) -> String {
        let variables = (0..<repoCount).map { "$o\($0): String!, $n\($0): String!" }.joined(separator: ", ")
        let aliases = (0..<repoCount).map { "  r\($0): repository(owner: $o\($0), name: $n\($0)) { ...Deploys }" }
        return """
        query(\(variables)) {
        \(aliases.joined(separator: "\n"))
        }
        fragment Deploys on Repository {
          defaultBranchRef { name target { oid } }
          environments(first: 20) { nodes { name } }
          deployments(first: 30, orderBy: {field: CREATED_AT, direction: DESC}) { nodes { \(deploymentFields) } }
        }
        """
    }

    /// The second request, only when some environment had no deployment among its repo's newest: that environment's
    /// latest, one alias each (`r0` repo, `e1` environment), names passed as variables. Also one point.
    static func latestDeploymentsQuery(_ wanted: [(repoIndex: Int, environments: [String])]) -> String {
        var variables: [String] = []
        var repos: [String] = []
        for (repoIndex, environments) in wanted {
            variables.append("$o\(repoIndex): String!, $n\(repoIndex): String!")
            let aliases = environments.indices.map { index in
                variables.append("$e\(repoIndex)_\(index): String!")
                return "    e\(index): deployments(environments: [$e\(repoIndex)_\(index)], first: 1, "
                    + "orderBy: {field: CREATED_AT, direction: DESC}) { nodes { \(deploymentFields) } }"
            }
            repos.append("  r\(repoIndex): repository(owner: $o\(repoIndex), name: $n\(repoIndex)) {\n\(aliases.joined(separator: "\n"))\n  }")
        }
        return "query(\(variables.joined(separator: ", "))) {\n\(repos.joined(separator: "\n"))\n}"
    }

    /// At most two GraphQL requests: every repo's newest deployments and environments, then the latest deployment
    /// of each environment those didn't include.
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
        var fetch = Self.deployments(response, repos: repos)

        let wanted = Self.latestDeploymentsWanted(fetch, repos: repos)
        guard !wanted.isEmpty else { return fetch }
        for (repoIndex, environments) in wanted {
            for (index, name) in environments.enumerated() { variables["e\(repoIndex)_\(index)"] = name }
        }
        // Only the repos (and environments) asked about.
        let asked = Set(wanted.flatMap { item in ["o\(item.repoIndex)", "n\(item.repoIndex)"] })
        variables = variables.filter { $0.key.hasPrefix("e") || asked.contains($0.key) }
        do {
            let latest: GraphQLResult<[String: Lossy<[String: Lossy<DeployRepoNode.Connection>]>]> =
                try await graphQLResult(Self.latestDeploymentsQuery(wanted), variables: variables)
            Self.mergeLatest(latest, wanted: wanted, repos: repos, into: &fetch)
        } catch let error as ClientError {
            switch error {
            case .unauthorized, .rateLimited: throw error
            default: Self.markIncomplete(wanted, repos: repos, error: error, into: &fetch)
            }
        } catch {
            Self.markIncomplete(wanted, repos: repos, error: error, into: &fetch)
        }
        return fetch
    }

    /// The same, from response bodies (for tests). `latest` is the second request's, when one is needed.
    static func deployments(json: Data, latest: Data? = nil, repos: [String]) throws -> DeploysFetch {
        var fetch = deployments(try decodeGraphQL(json) as GraphQLResult<[String: Lossy<DeployRepoNode>]>, repos: repos)
        let wanted = latestDeploymentsWanted(fetch, repos: repos)
        if let latest, !wanted.isEmpty {
            mergeLatest(try decodeGraphQL(latest), wanted: wanted, repos: repos, into: &fetch)
        }
        return fetch
    }

    private static func deployments(_ response: GraphQLResult<[String: Lossy<DeployRepoNode>]>, repos: [String]) -> DeploysFetch {
        var result: [String: RepoDeployments] = [:]
        var missing: [String: [String]] = [:]
        for (index, repo) in repos.enumerated() {
            // Null (SAML, a timeout) or a connection that errored: the caller keeps what it had.
            guard let node = response.data["r\(index)"]?.value, let connection = node.deployments else { continue }
            let deployments = connection.nodes.compactMap { $0.value?.deployment }
            result[repo] = RepoDeployments(
                defaultBranch: node.defaultBranchRef?.name,
                headSHA: node.defaultBranchRef?.target?.oid,
                deployments: deployments
            )
            let seen = Set(deployments.map(\.environment))
            let names = (node.environments?.nodes ?? []).compactMap { $0.value?.name }.filter { !seen.contains($0) }
            if !names.isEmpty { missing[repo] = names }
        }
        // A chosen repo that was deleted or renamed has nothing to deploy; that's not worth a warning every poll.
        let errors = response.errors.filter { $0.type != "NOT_FOUND" }.map(\.message)
        return DeploysFetch(repos: result, errors: errors, missing: missing)
    }

    /// Which environments to look up, by repo index, within `latestDeploymentsLimit`.
    private static func latestDeploymentsWanted(_ fetch: DeploysFetch, repos: [String]) -> [(repoIndex: Int, environments: [String])] {
        var budget = latestDeploymentsLimit
        var wanted: [(repoIndex: Int, environments: [String])] = []
        for (index, repo) in repos.enumerated() {
            guard let names = fetch.missing[repo], budget > 0 else { continue }
            let taken = Array(names.prefix(budget))
            budget -= taken.count
            wanted.append((index, taken))
        }
        return wanted
    }

    private static func mergeLatest(_ response: GraphQLResult<[String: Lossy<[String: Lossy<DeployRepoNode.Connection>]>]>,
                                    wanted: [(repoIndex: Int, environments: [String])], repos: [String],
                                    into fetch: inout DeploysFetch) {
        for (repoIndex, environments) in wanted {
            let repo = repos[repoIndex]
            let aliases = response.data["r\(repoIndex)"]?.value
            for index in environments.indices {
                // Errored or nulled: the caller keeps the last deployment it saw there.
                guard let connection = aliases?["e\(index)"]?.value else {
                    fetch.repos[repo]?.environmentsIncomplete = true
                    continue
                }
                fetch.repos[repo]?.deployments += connection.nodes.compactMap { $0.value?.deployment }
            }
            // More environments than were looked up.
            if environments.count < fetch.missing[repo]?.count ?? 0 { fetch.repos[repo]?.environmentsIncomplete = true }
        }
        for (index, repo) in repos.enumerated() where fetch.missing[repo] != nil && !wanted.contains(where: { $0.repoIndex == index }) {
            fetch.repos[repo]?.environmentsIncomplete = true
        }
        fetch.errors += response.errors.filter { $0.type != "NOT_FOUND" }.map(\.message)
    }

    private static func markIncomplete(_ wanted: [(repoIndex: Int, environments: [String])], repos: [String], error: Error,
                                       into fetch: inout DeploysFetch) {
        for repo in fetch.missing.keys { fetch.repos[repo]?.environmentsIncomplete = true }
        fetch.errors.append(error.localizedDescription)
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

struct DeployRepoNode: Decodable, Sendable {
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

    struct Environments: Decodable, Sendable {
        struct Node: Decodable, Sendable { let name: String }
        let nodes: [Lossy<Node>]
    }

    let defaultBranchRef: Branch?
    /// nil when it errored.
    let deployments: Connection?
    /// nil when it errored (then only the newest deployments are known).
    let environments: Environments?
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
