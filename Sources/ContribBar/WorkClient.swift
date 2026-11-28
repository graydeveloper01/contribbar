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
          number title url isDraft createdAt updatedAt headRefName headRefOid
          repository { nameWithOwner }
          author { login }
          reviewDecision mergeable additions deletions
          commits(last: 1) { nodes { commit { statusCheckRollup { state contexts(first: 50) { totalCount nodes {
            __typename
            ... on CheckRun { name status conclusion detailsUrl startedAt completedAt }
            ... on StatusContext { context state targetUrl createdAt }
          } } } } } }
          timelineItems(itemTypes: [REVIEW_REQUESTED_EVENT], last: 10) { nodes {
            ... on ReviewRequestedEvent { createdAt requestedReviewer { ... on User { login } } }
          } }
        }
        """
    }

    /// A search that comes back null (a partial error) keeps its list from `previous`, so one bad poll
    /// doesn't make PRs vanish from the panel and the menu bar.
    func fetchPullRequests(includeInvolved: Bool, previous: PullRequestLists = .init()) async throws -> PullRequestLists {
        let data: PRSearchData = try await graphQL(Self.pullRequestsQuery(includeInvolved: includeInvolved))
        let me = data.viewer.login
        func prs(_ search: PRSearchData.Search?, else fallback: [PullRequest]) -> [PullRequest] {
            guard let search else { return fallback }
            return search.nodes.compactMap { $0.value?.pullRequest(viewer: me) }
        }
        return PullRequestLists(
            authored: prs(data.authored, else: previous.authored),
            assigned: prs(data.assigned, else: previous.assigned),
            directReviewRequests: prs(data.direct, else: previous.directReviewRequests),
            allReviewRequests: prs(data.requested, else: previous.allReviewRequests),
            involved: includeInvolved ? prs(data.involved, else: previous.involved ?? []) : nil
        )
    }

    // MARK: Transport

    /// Posts a GraphQL query, retrying transient failures. Partial results are accepted: an org enforcing
    /// SAML SSO, for one, nulls out its PRs and adds an error, but everything else should still show.
    func graphQL<T: Decodable & Sendable>(_ query: String, variables: [String: String] = [:]) async throws -> T {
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

    private func graphQLOnce<T: Decodable>(_ query: String, variables: [String: String]) async throws -> T {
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

        let decoded = try Self.decoder.decode(GraphQLEnvelope<T>.self, from: body)
        if let data = decoded.data { return data }
        throw ClientError.api(decoded.errors?.first?.message ?? "GitHub returned no data.")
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
}

private struct GraphQLEnvelope<T: Decodable>: Decodable {
    struct GraphQLError: Decodable { let message: String }
    let data: T?
    let errors: [GraphQLError]?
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
    let headRefName: String?
    let headRefOid: String?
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
            reviewRequestedAt: (mine ?? events.last)?.createdAt,
            headSHA: headRefOid,
            headRefName: headRefName
        )
    }
}
