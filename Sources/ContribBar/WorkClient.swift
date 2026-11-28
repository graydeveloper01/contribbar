import Foundation

/// GitHub API calls for the Work section, made with the GitHub CLI's token.
/// Errors reuse `GitHubClient.ClientError`, so `GitHubClient.isTransient` decides what's retried.
struct WorkClient {
    let token: String
    var session: URLSession = .shared
    /// Waits before each retry of a transient failure (so 1 try + 2 retries by default).
    var retryDelays: [Duration] = [.seconds(1), .seconds(3)]

    typealias ClientError = GitHubClient.ClientError

    // MARK: Pull requests

    /// Every PR list in one request: aliased searches share the PR fields through a fragment.
    static func pullRequestsQuery(includeInvolved: Bool) -> String {
        let open = "is:open is:pr archived:false"
        var searches = [
            ("authored", "\(open) author:@me"),
            ("assigned", "\(open) assignee:@me"),
            ("direct", "\(open) user-review-requested:@me"),
            ("requested", "\(open) review-requested:@me"),
        ]
        if includeInvolved { searches.append(("involved", "\(open) involves:@me")) }
        let aliases = searches.map { alias, query in
            "  \(alias): search(type: ISSUE, first: 50, query: \"\(query)\") { nodes { ...PR } }"
        }
        return """
        query {
          viewer { login }
        \(aliases.joined(separator: "\n"))
        }
        fragment PR on PullRequest {
          number title url isDraft createdAt updatedAt
          repository { nameWithOwner }
          author { login }
          reviewDecision mergeable additions deletions
          commits(last: 1) { nodes { commit { statusCheckRollup { state contexts(first: 50) { totalCount nodes {
            __typename
            ... on CheckRun { name status conclusion detailsUrl startedAt completedAt }
            ... on StatusContext { context state targetUrl }
          } } } } } }
          timelineItems(itemTypes: [REVIEW_REQUESTED_EVENT], last: 10) { nodes {
            ... on ReviewRequestedEvent { createdAt requestedReviewer { ... on User { login } } }
          } }
        }
        """
    }

    func fetchPullRequests(includeInvolved: Bool) async throws -> PullRequestLists {
        let data: PRSearchData = try await graphQL(Self.pullRequestsQuery(includeInvolved: includeInvolved))
        let me = data.viewer.login
        func prs(_ search: PRSearchData.Search?) -> [PullRequest] {
            (search?.nodes ?? []).compactMap { $0.value?.pullRequest(viewer: me) }
        }
        return PullRequestLists(
            authored: prs(data.authored),
            assigned: prs(data.assigned),
            directReviewRequests: prs(data.direct),
            allReviewRequests: prs(data.requested),
            involved: includeInvolved ? prs(data.involved) : nil
        )
    }

    // MARK: Transport

    /// Posts a GraphQL query, retrying transient failures. Partial results are accepted: an org enforcing
    /// SAML SSO, for one, nulls out its PRs and adds an error, but everything else should still show.
    func graphQL<T: Decodable & Sendable>(_ query: String) async throws -> T {
        var attempt = 0
        while true {
            do {
                return try await graphQLOnce(query)
            } catch where GitHubClient.isTransient(error) && attempt < retryDelays.count {
                try await Task.sleep(for: retryDelays[attempt])
                attempt += 1
            }
        }
    }

    private func graphQLOnce<T: Decodable>(_ query: String) async throws -> T {
        var request = URLRequest(url: URL(string: "https://api.github.com/graphql")!)
        request.httpMethod = "POST"
        request.setValue("bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("ContribBar", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30
        request.httpBody = try JSONSerialization.data(withJSONObject: ["query": query])

        let (body, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw ClientError.unauthorized }
        guard (200..<300).contains(status) else { throw ClientError.http(status) }

        let decoded = try Self.decoder.decode(GraphQLEnvelope<T>.self, from: body)
        if let data = decoded.data { return data }
        throw ClientError.api(decoded.errors?.first?.message ?? "GitHub returned no data.")
    }

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

private struct GraphQLEnvelope<T: Decodable>: Decodable {
    struct GraphQLError: Decodable { let message: String }
    let data: T?
    let errors: [GraphQLError]?
}

/// Decodes to nil instead of failing the whole list (SAML-nulled nodes, or a node of an unexpected type).
private struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

private struct PRSearchData: Decodable, Sendable {
    struct Viewer: Decodable { let login: String }
    struct Search: Decodable { let nodes: [Lossy<PRNode>] }

    let viewer: Viewer
    let authored: Search?
    let assigned: Search?
    let direct: Search?
    let requested: Search?
    let involved: Search?
}

private struct PRNode: Decodable {
    struct Repository: Decodable { let nameWithOwner: String }
    struct Actor: Decodable { let login: String }
    struct Commits: Decodable { let nodes: [CommitNode] }
    struct CommitNode: Decodable { let commit: Commit }
    struct Commit: Decodable { let statusCheckRollup: Rollup? }
    struct Rollup: Decodable {
        let state: String
        let contexts: Contexts
    }
    struct Contexts: Decodable {
        let totalCount: Int
        let nodes: [Lossy<Context>]
    }
    /// A CheckRun or a StatusContext, flattened (the other type's fields are absent).
    struct Context: Decodable {
        let __typename: String
        let name: String?
        let status: String?
        let conclusion: String?
        let detailsUrl: URL?
        let startedAt: Date?
        let completedAt: Date?
        let context: String?
        let state: String?
        let targetUrl: URL?

        var check: PRCheck? {
            switch __typename {
            case "CheckRun":
                guard let name, let status else { return nil }
                return PRCheck(name: name, state: PRCheck.checkRunState(status: status, conclusion: conclusion),
                               url: detailsUrl, startedAt: startedAt, completedAt: completedAt)
            case "StatusContext":
                guard let context, let state else { return nil }
                return PRCheck(name: context, state: PRCheck.statusContextState(state),
                               url: targetUrl, startedAt: nil, completedAt: nil)
            default:
                return nil
            }
        }
    }
    struct Timeline: Decodable { let nodes: [Lossy<RequestEvent>] }
    struct RequestEvent: Decodable {
        struct Reviewer: Decodable { let login: String? }  // only Users carry a login; teams decode empty
        let createdAt: Date
        let requestedReviewer: Reviewer?
    }

    let number: Int
    let title: String
    let url: URL
    let isDraft: Bool
    let createdAt: Date
    let updatedAt: Date
    let repository: Repository
    let author: Actor?
    let reviewDecision: String?
    let mergeable: String?
    let additions: Int
    let deletions: Int
    let commits: Commits
    let timelineItems: Timeline

    func pullRequest(viewer: String) -> PullRequest {
        let rollup = commits.nodes.last?.commit.statusCheckRollup
        let events = timelineItems.nodes.compactMap(\.value)
        // Prefer the request addressed to you by name; a team request (or a reviewer the token can't see) has no login.
        let mine = events.last { $0.requestedReviewer?.login?.caseInsensitiveCompare(viewer) == .orderedSame }
        return PullRequest(
            number: number,
            title: title,
            url: url,
            isDraft: isDraft,
            createdAt: createdAt,
            updatedAt: updatedAt,
            repository: repository.nameWithOwner,
            author: author?.login,
            reviewDecision: reviewDecision.flatMap(ReviewDecision.init(rawValue:)),
            mergeable: mergeable.flatMap(Mergeable.init(rawValue:)) ?? .unknown,
            additions: additions,
            deletions: deletions,
            checks: rollup?.contexts.nodes.compactMap { $0.value?.check } ?? [],
            checkCount: rollup?.contexts.totalCount ?? 0,
            rollupState: rollup?.state,
            reviewRequestedAt: (mine ?? events.last)?.createdAt
        )
    }
}
