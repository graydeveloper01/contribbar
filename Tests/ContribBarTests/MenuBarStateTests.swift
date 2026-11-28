import Foundation
import Testing
@testable import ContribBar

private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

private func pr(_ number: Int, ci: CIStatus, live: Bool = true, approved: Bool = false) -> PullRequest {
    let checks: [PRCheck] = switch ci {
    case .failed: [PRCheck(name: "test", state: .failed, url: nil, startedAt: nil, completedAt: nil)]
    case .running: [PRCheck(name: "build", state: .running, url: nil, startedAt: now.addingTimeInterval(-60),
                            completedAt: nil, isInProgress: live)]
    case .passed: [PRCheck(name: "build", state: .passed, url: nil, startedAt: nil, completedAt: nil)]
    case .none: []
    }
    return PullRequest(
        number: number, title: "PR", url: URL(string: "https://github.com/a/b/pull/\(number)")!, isDraft: false,
        createdAt: now, updatedAt: now, repository: "a/b", author: "me", reviewDecision: approved ? .approved : nil,
        mergeable: .mergeable, additions: 0, deletions: 0, checks: checks, checkCount: checks.count, rollupState: nil,
        reviewRequestedAt: nil
    )
}

private func flight(_ started: TimeInterval, typical: TimeInterval?, kind: WorkMenuBarState.InFlight.Kind = .ci) -> WorkMenuBarState.InFlight {
    .init(kind: kind, startedAt: now.addingTimeInterval(-started), typical: typical)
}

@Suite struct MenuBarStateTests {
    @Test func dotsWorstFirstMaxSix() {
        let yours = [pr(1, ci: .passed), pr(2, ci: .none), pr(3, ci: .running), pr(4, ci: .failed)]
            + (5...9).map { pr($0, ci: .passed) }
        let state = WorkMenuBarState.make(yours: yours, inFlight: [], needsYou: 0, finished: [:], now: now)
        #expect(state.dots.map(\.status) == [.failed, .running, .passed, .passed, .passed, .passed])
        #expect(state.pullRequestCount == 9)
        #expect(state.hasSpinner && state.isAnimating)
    }

    @Test func queuedChecksDoNotSpin() {
        let state = WorkMenuBarState.make(yours: [pr(1, ci: .running, live: false)], inFlight: [], needsYou: 0, finished: [:], now: now)
        #expect(state.dots.map(\.status) == [.pending])
        #expect(!state.isAnimating)
    }

    @Test func countdownIsSoonestOnTimeRun() {
        let state = WorkMenuBarState.make(
            yours: [pr(1, ci: .running)],
            inFlight: [flight(380, typical: 310), flight(192, typical: 245), flight(10, typical: nil)],
            needsYou: 2, finished: [:], now: now
        )
        #expect(state.countdown == .init(kind: .ci, remaining: 53))
        #expect(state.countdown?.text == "0:53")
        #expect(state.others == 2)
        #expect(state.needsYou == 2)
    }

    @Test func lateAndDeployCountdowns() {
        let late = WorkMenuBarState.make(yours: [], inFlight: [flight(370, typical: 310)], needsYou: 0, finished: [:], now: now)
        #expect(late.countdown?.isLate == true)
        #expect(late.countdown?.text == "1m over")
        #expect(late.others == 0)

        let deploy = WorkMenuBarState.make(yours: [], inFlight: [flight(20, typical: 60, kind: .deploy), flight(10, typical: 300)],
                                           needsYou: 0, finished: [:], now: now)
        #expect(deploy.countdown?.kind == .deploy)
        #expect(deploy.others == 1)

        let unknown = WorkMenuBarState.make(yours: [], inFlight: [flight(20, typical: nil)], needsYou: 0, finished: [:], now: now)
        #expect(unknown.countdown == nil && unknown.others == 1)
    }

    @Test func haloForTwoMinutes() {
        let done = pr(1, ci: .passed)
        let fresh = WorkMenuBarState.make(yours: [done], inFlight: [], needsYou: 0, finished: [done.id: now.addingTimeInterval(-30)], now: now)
        #expect(fresh.dots.first?.halo == true)
        let old = WorkMenuBarState.make(yours: [done], inFlight: [], needsYou: 0, finished: [done.id: now.addingTimeInterval(-200)], now: now)
        #expect(old.dots.first?.halo == false)
        #expect(WorkMenuBarState.nextHaloExpiry([done.id: now.addingTimeInterval(-30)], now: now) == now.addingTimeInterval(90))
    }

    @Test func summary() {
        let state = WorkMenuBarState.make(
            yours: [pr(1, ci: .failed), pr(2, ci: .running), pr(3, ci: .passed)],
            inFlight: [flight(192, typical: 245)], needsYou: 2, finished: [:], now: now
        )
        #expect(state.summary == "3 open pull requests: 1 failed, 1 running, 1 passed (about 53 seconds left). 2 waiting on you.")
        let quiet = WorkMenuBarState.make(yours: [pr(1, ci: .passed)], inFlight: [], needsYou: 0, finished: [:], now: now)
        #expect(quiet.summary == "1 open pull request, checks passed.")
    }

    @Test func contributionsGlyphPriority() {
        #expect(ContributionsGlyph.make(yours: [pr(1, ci: .failed), pr(2, ci: .running)], reviews: 1, liveRuns: true, now: now) == .failed)
        #expect(ContributionsGlyph.make(yours: [pr(2, ci: .running)], reviews: 1, liveRuns: false, now: now) == .needsYou)
        #expect(ContributionsGlyph.make(yours: [pr(2, ci: .running)], reviews: 0, liveRuns: false, now: now) == .running)
        #expect(ContributionsGlyph.make(yours: [pr(2, ci: .running, live: false)], reviews: 0, liveRuns: false, now: now) == nil)
        #expect(ContributionsGlyph.make(yours: [pr(3, ci: .passed, approved: true)], reviews: 0, liveRuns: false, now: now) == .ready)
        #expect(ContributionsGlyph.make(yours: [], reviews: 0, liveRuns: true, now: now) == .running)
    }
}

@Suite struct RollupFloorTests {
    @Test func rollupSetsTheFloor() {
        let passed = [PRCheck(name: "a", state: .passed, url: nil, startedAt: nil, completedAt: nil)]
        // A failure past the 50 fetched checks still shows.
        #expect(CIStatus.of(passed, rollupState: "FAILURE") == .failed)
        #expect(CIStatus.of(passed, rollupState: "PENDING") == .running)
        #expect(CIStatus.of(passed, rollupState: "SUCCESS") == .passed)
    }
}
