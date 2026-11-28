import Foundation

/// Everything the menu bar shows in Work mode, decided from data alone so it can be tested.
struct WorkMenuBarState: Equatable {
    struct Dot: Equatable {
        /// Worst first. `pending` is queued, waiting or stuck checks: shown, but nothing to spin for.
        enum Status: Int, Comparable {
            case none, passed, pending, running, failed
            static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
        }

        let status: Status
        /// Its checks finished in the last couple of minutes.
        var halo = false

        static func status(of pr: PullRequest, now: Date) -> Status {
            switch pr.ci {
            case .failed: .failed
            case .running: pr.liveChecks(now: now).isEmpty ? .pending : .running
            case .passed: .passed
            case .none: .none
            }
        }
    }

    /// A run that counts toward the countdown: a CI run, or a deploy.
    struct InFlight: Equatable, Sendable {
        enum Kind: Sendable { case ci, deploy }

        let kind: Kind
        let startedAt: Date
        let typical: TimeInterval?
        /// A deploy's environment, for the tooltip: "deploy to production".
        var environment: String? = nil
    }

    struct Countdown: Equatable {
        let kind: InFlight.Kind
        /// Seconds left; negative once past the usual time.
        let remaining: TimeInterval
        var environment: String? = nil

        var isLate: Bool { remaining < 0 }
        /// "0:53", or "1m over" once late.
        var text: String { isLate ? RunEstimate.shortOver(-remaining) : RunEstimate.clock(remaining) }
    }

    static let maxDots = 6
    static let haloDuration: TimeInterval = 120

    var dots: [Dot] = []
    /// All your open PRs, which can be more than the dots shown.
    var pullRequestCount = 0
    var countdown: Countdown?
    /// Runs in progress besides the countdown's.
    var others = 0
    /// Reviews and deploy approvals waiting on you.
    var needsYou = 0
    /// The deploy approvals among them.
    var approvals = 0

    var hasSpinner: Bool { dots.contains { $0.status == .running } }
    /// Needs a timer: spinning dots, or a countdown ticking.
    var isAnimating: Bool { hasSpinner || countdown != nil }

    /// - Parameters:
    ///   - yours: your open PRs, already filtered.
    ///   - inFlight: live CI runs (and deploys) on your PRs and chosen repos: executing and recently started.
    ///     Queued, waiting and stuck runs aren't counted.
    ///   - needsYou: reviews waiting on you; `approvals`: deploys only you (among others) can approve.
    ///   - finished: when each PR's checks last stopped running.
    static func make(
        yours: [PullRequest], inFlight: [InFlight], needsYou: Int, approvals: Int = 0, finished: [URL: Date], now: Date
    ) -> WorkMenuBarState {
        let all = yours.map { pr in
            let status = Dot.status(of: pr, now: now)
            let halo = pr.ci != .running && finished[pr.id].map { now.timeIntervalSince($0) < haloDuration } == true
            return Dot(status: status, halo: halo)
        }
        // Worst first; a stable sort keeps the PR tab's order within each status.
        let dots = all.enumerated().sorted { a, b in
            a.element.status != b.element.status ? a.element.status > b.element.status : a.offset < b.offset
        }.map(\.element).prefix(maxDots)

        // The soonest to finish: on-time runs before late ones, which before ones with no estimate.
        let timed = inFlight.compactMap { run -> Countdown? in
            guard let typical = run.typical, typical > 0 else { return nil }
            return Countdown(kind: run.kind, remaining: typical - now.timeIntervalSince(run.startedAt), environment: run.environment)
        }
        let countdown = timed.filter { !$0.isLate }.min { $0.remaining < $1.remaining }
            ?? timed.max { $0.remaining < $1.remaining }  // all late: the least late
        return WorkMenuBarState(
            dots: Array(dots),
            pullRequestCount: yours.count,
            countdown: countdown,
            others: inFlight.count - (countdown == nil ? 0 : 1),
            needsYou: needsYou + approvals,
            approvals: approvals
        )
    }

    /// When the next halo goes out, so the menu bar can redraw then.
    static func nextHaloExpiry(_ finished: [URL: Date], now: Date) -> Date? {
        finished.values.map { $0.addingTimeInterval(haloDuration) }.filter { $0 > now }.min()
    }

    /// Tooltip and VoiceOver: "3 open pull requests: 1 failed, 1 running (about 53 seconds left). 2 waiting on you."
    var summary: String {
        var text = pullRequestCount == 1 ? "1 open pull request" : "\(pullRequestCount) open pull requests"
        let all = dots.map(\.status)
        var parts: [String] = []
        let failed = all.count { $0 == .failed }
        let running = all.count { $0 == .running }
        let pending = all.count { $0 == .pending }
        let passed = all.count { $0 == .passed }
        if failed > 0 { parts.append("\(failed) failed") }
        if running > 0 { parts.append("\(running) running") }
        if pending > 0 { parts.append("\(pending) waiting to run") }
        if passed > 0, failed + running + pending > 0 { parts.append("\(passed) passed") }
        if !parts.isEmpty {
            text += ": " + parts.joined(separator: ", ")
        } else if passed > 0, passed == pullRequestCount {
            text += passed == 1 ? ", checks passed" : ", all checks passed"
        }
        if let countdown {
            // "deploy to production, about 40 seconds left"
            let what = countdown.kind == .deploy ? "deploy\(countdown.environment.map { " to \($0)" } ?? ""), " : ""
            text += countdown.isLate
                ? " (\(what)running \(Self.spoken(-countdown.remaining)) over its usual time)"
                : " (\(what)about \(Self.spoken(countdown.remaining)) left)"
        }
        text += "."
        if others > 0 { text += others == 1 ? " 1 more run in progress." : " \(others) more runs in progress." }
        let reviews = needsYou - approvals
        if reviews > 0 { text += " \(reviews) waiting on you." }
        if approvals > 0 { text += approvals == 1 ? " 1 deploy waiting for your approval." : " \(approvals) deploys waiting for your approval." }
        return text
    }

    /// "53 seconds", "2 minutes".
    static func spoken(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return s == 1 ? "1 second" : "\(s) seconds" }
        let m = Int((seconds / 60).rounded())
        return m == 1 ? "1 minute" : "\(m) minutes"
    }
}

/// The one status glyph after the count in Contributions mode: failed › needs you › running › ready.
enum ContributionsGlyph: Equatable {
    case failed, needsYou, running, ready

    /// `liveRuns`: CI runs (or deploys) executing now, outside your PRs' checks too.
    static func make(yours: [PullRequest], reviews: Int, liveRuns: Bool, now: Date) -> ContributionsGlyph? {
        if yours.contains(where: { $0.ci == .failed }) { return .failed }
        if reviews > 0 { return .needsYou }
        if liveRuns || yours.contains(where: { !$0.liveChecks(now: now).isEmpty }) { return .running }
        if yours.contains(where: { $0.chip == .readyToMerge }) { return .ready }
        return nil
    }

    var summary: String {
        switch self {
        case .failed: "Checks failed on one of your pull requests."
        case .needsYou: "A review or deploy approval is waiting on you."
        case .running: "CI is running."
        case .ready: "A pull request is ready to merge."
        }
    }
}
