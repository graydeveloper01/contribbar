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
    /// Shared across refreshes: once GitHub says to back off, requests fail at once until it said to resume.
    var rateLimits: RateLimits?

    typealias ClientError = GitHubClient.ClientError

    // MARK: Pull requests

    /// Searches whose PRs are review requests, which also fetch who was requested and when.
    static let requestAliases: Set<String> = ["direct", "requested"]

    /// Every PR list in one request: aliased searches share the PR fields through a fragment. Only the
    /// review-request searches fetch request events and pending reviewers, to keep the query's cost down.
    static func pullRequestsQuery(includeInvolved: Bool) -> String {
        let open = "is:open is:pr archived:false"
        // Search's default "best match" order can shuffle which 50 come back from one poll to the next, making
        // a request look new; a new request updates its PR, so the most recently updated ones are the ones to keep.
        let recent = "sort:updated-desc"
        var searches = [
            ("authored", "\(open) author:@me"),
            ("assigned", "\(open) assignee:@me"),
            ("direct", "\(open) user-review-requested:@me \(recent)"),
            ("requested", "\(open) review-requested:@me \(recent)"),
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
        // Only the request searches carry a request time: the same PR kept from "authored" or "assigned" has none.
        let requestedBefore = Dictionary(
            (previous.directReviewRequests + previous.allReviewRequests).map { ($0.id, $0.reviewRequestedAt) },
            uniquingKeysWith: { a, b in a ?? b }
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
                let checksErrored = node.commits == nil || fields.contains("commits")
                // With nothing to fall back on, "no checks" is made up: it mustn't look like a change once they load.
                if checksErrored { pr.checksIncomplete = before[pr.id]?.checksIncomplete ?? true }
                if checksErrored, let old = before[pr.id] {
                    pr.checks = old.checks
                    pr.checkCount = old.checkCount
                    pr.rollupState = old.rollupState
                }
                if isRequests && (node.timelineItems == nil || !fields.isDisjoint(with: ["timelineItems", "reviewRequests"])),
                   let old = requestedBefore[pr.id] {
                    pr.reviewRequestedAt = old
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
        try rateLimits?.check(RateLimits.graphQL)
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
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        if status == 401 { throw ClientError.unauthorized }
        try noteRateLimit(http, status: status, body: body, resource: RateLimits.graphQL)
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
        let resource = RateLimits.resource(forREST: url)
        try rateLimits?.check(resource)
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
        try noteRateLimit(http, status: status, body: body, resource: resource)
        guard (200..<300).contains(status) else { throw ClientError.http(status) }
        cache?.record(notModified: false)
        if let etag = http?.value(forHTTPHeaderField: "ETag") { cache?.store(url: url, etag: etag, body: body) }
        return body
    }

    /// Records a rate limit for every later request to the same resource, and throws if this one was refused by it.
    /// GitHub names the resource whose limit it counted; a secondary limit or `Retry-After` may not, and then
    /// it holds the API that hit it (`resource`).
    private func noteRateLimit(_ http: HTTPURLResponse?, status: Int, body: Data, resource: String) throws {
        var headers: [String: String] = [:]
        for name in ["retry-after", "x-ratelimit-remaining", "x-ratelimit-reset"] {
            headers[name] = http?.value(forHTTPHeaderField: name)
        }
        guard let limit = Self.rateLimit(status: status, headers: headers, body: body, now: .now) else { return }
        let named = http?.value(forHTTPHeaderField: "x-ratelimit-resource").flatMap { $0.isEmpty ? nil : $0.lowercased() }
        rateLimits?.record(limit.until, resource: named ?? resource)
        if limit.refused { throw ClientError.rateLimited(until: limit.until) }
    }

    /// GitHub's rate limits, for GraphQL and REST alike: a `Retry-After` on an error, a 429, a 403 with no requests
    /// remaining (or one about a secondary limit), or GraphQL's `RATE_LIMITED` error. Returns when to resume,
    /// and whether this response was refused; a response that used the last request still went through.
    /// `headers` are keyed lowercased.
    static func rateLimit(status: Int, headers: [String: String], body: Data, now: Date) -> (until: Date, refused: Bool)? {
        let ok = (200..<300).contains(status)
        if !ok, let seconds = headers["retry-after"].flatMap(TimeInterval.init), seconds >= 0 {
            return (now.addingTimeInterval(max(seconds, 1)), true)
        }
        let exhausted = headers["x-ratelimit-remaining"] == "0"
        let reset = headers["x-ratelimit-reset"].flatMap(TimeInterval.init).map(Date.init(timeIntervalSince1970:))
            .flatMap { $0 > now ? $0 : nil }
        // Without a reset time (a secondary limit), GitHub asks for at least a minute.
        let resume = (exhausted ? reset : nil) ?? now.addingTimeInterval(60)
        if status == 429 { return (resume, true) }
        if status == 403 && (exhausted || mentionsRateLimit(body)) { return (resume, true) }
        if ok && exhausted {
            // GraphQL refuses with a 200 and an error instead of data.
            return (resume, body.range(of: Data("RATE_LIMITED".utf8)) != nil)
        }
        return nil
    }

    private static func mentionsRateLimit(_ body: Data) -> Bool {
        String(decoding: body.prefix(4096), as: UTF8.self).localizedCaseInsensitiveContains("rate limit")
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

/// REST responses by URL, for conditional requests. Bounded by size: the least recently used go first.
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
        /// Least recently used first.
        var order: [URL] = []
        var bytes = 0
        var stats = Stats()

        mutating func touch(_ url: URL) {
            if let index = order.firstIndex(of: url) { order.remove(at: index) }
            order.append(url)
        }
    }

    private let state = Mutex(State())
    private let maxBytes: Int

    init(maxBytes: Int = 8 << 20) { self.maxBytes = maxBytes }

    var stats: Stats { state.withLock { $0.stats } }
    var bytes: Int { state.withLock { $0.bytes } }

    func entry(for url: URL) -> Entry? {
        state.withLock { state -> Entry? in
            guard let entry = state.entries[url] else { return nil }
            state.touch(url)
            return entry
        }
    }

    func store(url: URL, etag: String, body: Data) {
        guard body.count <= maxBytes else { return }
        state.withLock { state in
            if let old = state.entries.updateValue(Entry(etag: etag, body: body), forKey: url) {
                state.bytes -= old.body.count
                state.touch(url)
            } else {
                state.order.append(url)
            }
            state.bytes += body.count
            while state.bytes > maxBytes, !state.order.isEmpty {
                let evicted = state.order.removeFirst()
                state.bytes -= state.entries.removeValue(forKey: evicted)?.body.count ?? 0
            }
        }
    }

    func record(notModified: Bool) {
        state.withLock { notModified ? ($0.stats.notModified += 1) : ($0.stats.fetched += 1) }
    }
}

/// When GitHub said requests may resume after a rate limit, per resource: GitHub counts REST ("core"), GraphQL
/// ("graphql") and search separately, so running out of one doesn't stop the others. Shared by every client of one account.
final class RateLimits: Sendable {
    static let core = "core"
    static let graphQL = "graphql"
    static let search = "search"

    private let until = Mutex<[String: Date]>([:])

    /// The resource a REST GET counts against.
    static func resource(forREST url: URL) -> String {
        url.path.hasPrefix("/search/") ? search : core
    }

    /// Still limited at `now`: when it ends.
    func resumesAt(_ resource: String, now: Date = .now) -> Date? {
        until.withLock { $0[resource].flatMap { $0 > now ? $0 : nil } }
    }

    /// Every resource still limited at `now`, and when each ends.
    func limited(now: Date = .now) -> [String: Date] {
        until.withLock { $0.filter { $0.value > now } }
    }

    func record(_ date: Date, resource: String) {
        until.withLock { $0[resource] = max($0[resource] ?? date, date) }
    }

    /// Fails without a request while this resource is limited.
    func check(_ resource: String, now: Date = .now) throws {
        if let resume = resumesAt(resource, now: now) { throw GitHubClient.ClientError.rateLimited(until: resume) }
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
