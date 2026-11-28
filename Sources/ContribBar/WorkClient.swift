import Foundation
import Synchronization

/// GitHub API calls for the Work section, made with the GitHub CLI's token.
/// Errors reuse `GitHubClient.ClientError`, so `GitHubClient.isTransient` decides what's retried.
struct WorkClient {
    let token: String
    var session: URLSession = .shared
    /// ETags and bodies of earlier REST responses, shared across refreshes.
    var cache: RESTCache?
    /// Waits before each retry of a transient failure (so 1 try + 2 retries by default).
    var retryDelays: [Duration] = [.seconds(1), .seconds(3)]

    typealias ClientError = GitHubClient.ClientError

    // MARK: Pull requests

    /// Searches whose PRs are review requests, which also fetch who was requested and when.
    static let requestAliases: Set<String> = ["direct", "requested"]

    /// Every PR list in one request: aliased searches share the PR fields through a fragment. Only the
    /// review-request searches fetch request events and pending reviewers, to keep the query's cost down.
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
            let fragments = requestAliases.contains(alias) ? "...PR ...Requests" : "...PR"
            return "  \(alias): search(type: ISSUE, first: 50, query: \"\(query)\") { nodes { \(fragments) } }"
        }
        return """
        query {
          viewer { login }
        \(aliases.joined(separator: "\n"))
        }
        fragment PR on PullRequest {
          number title url isDraft createdAt updatedAt headRefName headRefOid
          repository { nameWithOwner }
          author { login }
          reviewDecision mergeable additions deletions
          commits(last: 1) { nodes { commit { statusCheckRollup { state contexts(first: 50) { totalCount nodes {
            __typename
            ... on CheckRun { name status conclusion detailsUrl startedAt completedAt }
            ... on StatusContext { context state targetUrl createdAt }
          } } } } } }
        }
        fragment Requests on PullRequest {
          reviewRequests(first: 10) { nodes { requestedReviewer { ...Reviewer } } }
          timelineItems(itemTypes: [REVIEW_REQUESTED_EVENT], last: 10) { nodes {
            ... on ReviewRequestedEvent { createdAt requestedReviewer { ...Reviewer } }
          } }
        }
        fragment Reviewer on RequestedReviewer {
          __typename
          ... on User { login }
          ... on Team { combinedSlug }
        }
        """
    }

    /// One poll's pull requests, plus what went missing from it.
    struct PRFetch: Sendable {
        var lists: PullRequestLists
        /// GraphQL errors that came with the data (SAML-protected orgs, timeouts on one PR's checks…).
        var errors: [String] = []
        /// PR nodes that came back null or didn't decode.
        var droppedNodes = 0
    }

    func fetchPullRequests(includeInvolved: Bool, previous: PullRequestLists = .init()) async throws -> PRFetch {
        let query = Self.pullRequestsQuery(includeInvolved: includeInvolved)
        let response: GraphQLResult<PRSearchData> = try await retrying { try await graphQLOnce(query, variables: [:]) }
        return Self.pullRequests(response, includeInvolved: includeInvolved, previous: previous)
    }

    /// The same, from a response body (for tests).
    static func pullRequests(json: Data, includeInvolved: Bool, previous: PullRequestLists = .init()) throws -> PRFetch {
        try pullRequests(decodeGraphQL(json), includeInvolved: includeInvolved, previous: previous)
    }

    /// Partial errors keep the last known data rather than showing less than before:
    /// - a search that comes back null keeps its whole list from `previous`;
    /// - a search whose PRs all came back null (an SSO session that just expired) keeps its list too;
    /// - a PR whose checks or review requests errored keeps those from its previous version.
    private static func pullRequests(
        _ response: GraphQLResult<PRSearchData>, includeInvolved: Bool, previous: PullRequestLists
    ) -> PRFetch {
        let data = response.data
        let me = data.viewer.login
        let hadErrors = !response.errors.isEmpty
        // Which fields of which PR nodes errored: ["authored", "nodes", 3, "commits", …] → authored[3] ∋ "commits".
        var broken: [String: [Int: Set<String>]] = [:]
        for error in response.errors {
            guard let path = error.path, path.count >= 4, case .key(let alias) = path[0], path[1] == .key("nodes"),
                  case .index(let index) = path[2], case .key(let field) = path[3] else { continue }
            broken[alias, default: [:]][index, default: []].insert(field)
        }
        let before = Dictionary(
            [previous.authored, previous.assigned, previous.directReviewRequests, previous.allReviewRequests,
             previous.involved ?? []].joined().map { ($0.id, $0) },
            uniquingKeysWith: { a, _ in a }
        )

        var dropped = 0
        func prs(_ alias: String, _ search: PRSearchData.Search?, else fallback: [PullRequest]) -> [PullRequest] {
            guard let search else { return fallback }
            let isRequests = requestAliases.contains(alias)
            var list: [PullRequest] = []
            for (index, node) in search.nodes.enumerated() {
                guard let node = node.value else { continue }
                var pr = node.pullRequest(viewer: me, isRequest: isRequests)
                let fields = broken[alias]?[index] ?? []
                if let old = before[pr.id] {
                    if node.commits == nil || fields.contains("commits") {
                        pr.checks = old.checks
                        pr.checkCount = old.checkCount
                        pr.rollupState = old.rollupState
                    }
                    if isRequests && (node.timelineItems == nil || !fields.isDisjoint(with: ["timelineItems", "reviewRequests"])) {
                        pr.reviewRequestedAt = old.reviewRequestedAt
                    }
                }
                list.append(pr)
            }
            let missing = search.nodes.count - list.count
            dropped += missing
            if hadErrors && missing > 0 && list.isEmpty { return fallback }
            return list
        }

        let lists = PullRequestLists(
            authored: prs("authored", data.authored, else: previous.authored),
            assigned: prs("assigned", data.assigned, else: previous.assigned),
            directReviewRequests: prs("direct", data.direct, else: previous.directReviewRequests),
            allReviewRequests: prs("requested", data.requested, else: previous.allReviewRequests),
            involved: includeInvolved ? prs("involved", data.involved, else: previous.involved ?? []) : nil
        )
        return PRFetch(lists: lists, errors: response.errors.map(\.message), droppedNodes: dropped)
    }

    // MARK: Transport

    /// Posts a GraphQL query, retrying transient failures. Partial results are accepted: an org enforcing
    /// SAML SSO, for one, nulls out its PRs and adds an error, but everything else should still show.
    func graphQL<T: Decodable & Sendable>(_ query: String, variables: [String: String] = [:]) async throws -> T {
        try await graphQLResult(query, variables: variables).data
    }

    /// The same, with the errors that came with partial data.
    func graphQLResult<T: Decodable & Sendable>(_ query: String, variables: [String: String] = [:]) async throws -> GraphQLResult<T> {
        try await retrying { try await graphQLOnce(query, variables: variables) }
    }

    private func retrying<T>(_ operation: () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            do {
                return try await operation()
            } catch where GitHubClient.isTransient(error) && attempt < retryDelays.count {
                try await Task.sleep(for: retryDelays[attempt])
                attempt += 1
            }
        }
    }

    private func graphQLOnce<T: Decodable>(_ query: String, variables: [String: String]) async throws -> GraphQLResult<T> {
        var request = URLRequest(url: URL(string: "https://api.github.com/graphql")!)
        request.httpMethod = "POST"
        request.setValue("bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("ContribBar", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30
        var payload: [String: Any] = ["query": query]
        if !variables.isEmpty { payload["variables"] = variables }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (body, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw ClientError.unauthorized }
        guard (200..<300).contains(status) else { throw ClientError.http(status) }

        return try Self.decodeGraphQL(body)
    }

    /// Data and any errors that came with it; no data at all is an error.
    static func decodeGraphQL<T: Decodable>(_ body: Data) throws -> GraphQLResult<T> {
        let decoded = try decoder.decode(GraphQLEnvelope<T>.self, from: body)
        guard let data = decoded.data else { throw ClientError.api(decoded.errors?.first?.message ?? "GitHub returned no data.") }
        return GraphQLResult(data: data, errors: decoded.errors ?? [])
    }

    /// GET on the REST API, retrying transient failures. With a cache, it sends the last ETag for this URL
    /// and reuses the stored body on 304, which GitHub doesn't count against the rate limit.
    func rest<T: Decodable & Sendable>(_ path: String, query: [String: String] = [:]) async throws -> T {
        let url = Self.restURL(path, query: query)
        let body = try await retrying { try await restOnce(url) }
        return try Self.restDecoder.decode(T.self, from: body)
    }

    private func restOnce(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)  // we handle ETags ourselves
        request.setValue("bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("ContribBar", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30
        let cached = cache?.entry(for: url)
        if let cached { request.setValue(cached.etag, forHTTPHeaderField: "If-None-Match") }

        let (body, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        if status == 304, let cached {
            cache?.record(notModified: true)
            return cached.body
        }
        if status == 401 { throw ClientError.unauthorized }
        guard (200..<300).contains(status) else { throw ClientError.http(status) }
        cache?.record(notModified: false)
        if let etag = http?.value(forHTTPHeaderField: "ETag") { cache?.store(url: url, etag: etag, body: body) }
        return body
    }

    /// Query values are percent-encoded strictly, so branch names with `+`, `&` or `#` survive.
    static func restURL(_ path: String, query: [String: String]) -> URL {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=#?/")
        let pairs = query.sorted { $0.key < $1.key }.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
        }
        let suffix = pairs.isEmpty ? "" : "?" + pairs.joined(separator: "&")
        return URL(string: "https://api.github.com\(path)\(suffix)")!
    }

    static let restDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// REST responses by URL, for conditional requests. Bounded: the oldest entries go first.
final class RESTCache: Sendable {
    struct Entry: Sendable {
        let etag: String
        let body: Data
    }

    struct Stats: Sendable, Equatable {
        var fetched = 0
        var notModified = 0
    }

    private struct State {
        var entries: [URL: Entry] = [:]
        var order: [URL] = []
        var stats = Stats()
    }

    private let state = Mutex(State())
    private let limit: Int

    init(limit: Int = 300) { self.limit = limit }

    var stats: Stats { state.withLock { $0.stats } }

    func entry(for url: URL) -> Entry? { state.withLock { $0.entries[url] } }

    func store(url: URL, etag: String, body: Data) {
        state.withLock { state in
            if state.entries.updateValue(Entry(etag: etag, body: body), forKey: url) == nil { state.order.append(url) }
            while state.order.count > limit { state.entries[state.order.removeFirst()] = nil }
        }
    }

    func record(notModified: Bool) {
        state.withLock { notModified ? ($0.stats.notModified += 1) : ($0.stats.fetched += 1) }
    }

    /// Another account: none of its responses should be reused.
    func removeAll() {
        state.withLock { $0 = State() }
    }
}

struct GraphQLFieldError: Decodable, Sendable {
    /// One step of the path to the field that failed: an object key or a list index.
    enum PathKey: Decodable, Equatable, Sendable {
        case key(String)
        case index(Int)

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let index = try? container.decode(Int.self) { self = .index(index) } else { self = .key(try container.decode(String.self)) }
        }
    }

    let message: String
    let path: [PathKey]?
    /// "NOT_FOUND", "FORBIDDEN"…, when GitHub says.
    var type: String? = nil
}

struct GraphQLResult<T> {
    let data: T
    let errors: [GraphQLFieldError]
}

extension GraphQLResult: Sendable where T: Sendable {}

private struct GraphQLEnvelope<T: Decodable>: Decodable {
    let data: T?
    let errors: [GraphQLFieldError]?
}

/// Decodes to nil instead of failing the whole list (SAML-nulled nodes, or a node of an unexpected type).
struct Lossy<T: Decodable>: Decodable {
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
        let createdAt: Date?

        var check: PRCheck? {
            switch __typename {
            case "CheckRun":
                guard let name, let status else { return nil }
                return PRCheck(name: name, state: PRCheck.checkRunState(status: status, conclusion: conclusion),
                               url: detailsUrl, startedAt: startedAt, completedAt: completedAt,
                               isInProgress: status == "IN_PROGRESS")
            case "StatusContext":
                guard let context, let state else { return nil }
                return PRCheck(name: context, state: PRCheck.statusContextState(state),
                               url: targetUrl, startedAt: createdAt, completedAt: nil,
                               isInProgress: state == "PENDING")
            default:
                return nil
            }
        }
    }
    /// A User, Team, Bot or Mannequin; only users and teams are matched.
    struct Reviewer: Decodable {
        let __typename: String?
        let login: String?
        let combinedSlug: String?

        var reviewer: ReviewRequests.Reviewer? {
            switch __typename {
            case "User": login.map { .user($0.lowercased()) }
            case "Team": combinedSlug.map { .team($0.lowercased()) }
            default: nil
            }
        }
    }
    struct Timeline: Decodable { let nodes: [Lossy<RequestEvent>] }
    struct RequestEvent: Decodable {
        let createdAt: Date
        let requestedReviewer: Reviewer?
    }
    struct PendingRequests: Decodable {
        struct Node: Decodable { let requestedReviewer: Reviewer? }
        let nodes: [Lossy<Node>]
    }

    let number: Int
    let title: String
    let url: URL
    let isDraft: Bool
    let createdAt: Date
    let updatedAt: Date
    let headRefName: String?
    let headRefOid: String?
    let repository: Repository
    let author: Actor?
    let reviewDecision: String?
    let mergeable: String?
    let additions: Int
    let deletions: Int
    /// Optional so a PR whose checks errored still shows (with its previous checks).
    let commits: Commits?
    /// Only fetched for review requests; nil there means they errored.
    let timelineItems: Timeline?
    let reviewRequests: PendingRequests?

    func pullRequest(viewer: String, isRequest: Bool) -> PullRequest {
        let rollup = commits?.nodes.last?.commit.statusCheckRollup
        var requestedAt: Date?
        if isRequest, let timelineItems {
            let events = timelineItems.nodes.compactMap(\.value).map {
                ReviewRequests.Event(at: $0.createdAt, reviewer: $0.requestedReviewer?.reviewer)
            }
            // Nobody visible still requested (reviewers the token can't see) is as good as not knowing.
            let pending = reviewRequests.map { Set($0.nodes.compactMap { $0.value?.requestedReviewer?.reviewer }) }
                .flatMap { $0.isEmpty ? nil : $0 }
            requestedAt = ReviewRequests.requestedAt(events: events, pending: pending, viewer: viewer)
        }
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
            reviewRequestedAt: requestedAt,
            headSHA: headRefOid,
            headRefName: headRefName
        )
    }
}
