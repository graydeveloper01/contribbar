import AppKit

/// Opens links that come from API data (check details, deploy logs, notification clicks). Only web pages:
/// a check's `detailsUrl` or a status's `targetUrl` is whatever its app posted, and must never launch
/// `file:`, an app's custom scheme, or anything else.
enum WebLink {
    /// http(s) with a host. Plain http is allowed for statuses from self-hosted CI.
    static func isSafe(_ url: URL?) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased(), let host = url.host(), !host.isEmpty else { return false }
        return scheme == "https" || scheme == "http"
    }

    static func open(_ url: URL?) {
        guard isSafe(url), let url else { return }
        NSWorkspace.shared.open(url)
    }
}
