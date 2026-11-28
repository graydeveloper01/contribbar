import AppKit
import Combine
import os
import SwiftUI

/// State for the Work section: whether it's available (via the GitHub CLI), pull requests, CI runs and chosen repos.
/// Polls on its own loop — fast while something is running, slow otherwise — separate from contributions.
@MainActor
final class WorkStore: ObservableObject {
    /// Launch with `CONTRIBBAR_DEMO=1` to show the mockups' sample data without gh or the network.
    /// `signed-out` and `mismatch` show those locked states instead.
    static let demo = ProcessInfo.processInfo.environment["CONTRIBBAR_DEMO"].flatMap { ["1", "signed-out", "mismatch"].contains($0) ? $0 : nil }
    static var isDemo: Bool { demo != nil }

    static let fastInterval: Duration = .seconds(20)
    static let slowInterval: Duration = .seconds(5 * 60)
    static let showInPanelKey = "workShowInPanel"
    /// Per refresh: at most this many jobs requests, and this many typical-duration lookups.
    static let jobsBudget = 6
    static let estimatesBudget = 6
    /// Runs are looked up for at most this many of your PRs.
    static let pullRequestRunsLimit = 10

    @Published private(set) var availability: WorkAvailability = .checking
    @Published private(set) var pullRequests = PullRequestLists()
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    /// The last poll mostly worked, but some of it errored (a SAML-protected org, a repo's runs): the footer
    /// says so while the panel keeps showing the last known data for those parts.
    @Published private(set) var partialWarning: String?
    /// gh is installed here but didn't answer in time (a Keychain prompt, say). Availability stays `.checking`.
    @Published private(set) var ghTimedOutPath: String?
    /// Every watched workflow run (your PRs' head commits and chosen repos' default branches), with jobs
    /// and typical durations attached where known. nil until CI has loaded once.
    @Published private(set) var ciRuns: [CIRun]?
    /// Your repos, for the picker and the default choice.
    @Published private(set) var repoList: RepoList?
    @Published private(set) var isLoadingRepos = false
    @Published private(set) var repoError: String?
    /// The repos CI on default branches and Deploys watch: yours, once edited, else the suggested ones.
    @Published private(set) var chosenRepos: [String] = []
    @Published private(set) var chosenAreCustom = false
    /// When each of your PRs' checks last stopped running (for the menu bar's halo).
    @Published private(set) var finishedAt: [URL: Date] = [:]
    /// Settings › "Show in panel". Off hides the mode switch and stops Work's polling.
    @Published var showInPanel = UserDefaults.standard.object(forKey: WorkStore.showInPanelKey) as? Bool ?? true {
        didSet {
            guard showInPanel != oldValue else { return }
            if !Self.isDemo { UserDefaults.standard.set(showInPanel, forKey: Self.showInPanelKey) }
            if showInPanel { pollNow() }
        }
    }
    @Published var filters = PRFilters.load() {
        didSet {
            guard filters != oldValue else { return }
            filters.save()
            // Only the involves filter changes what's fetched; the rest filter what's already here.
            if filters.involves != oldValue.involves { pollNow() }
        }
    }

    private static let log = Logger(subsystem: "local.contribbar", category: "work")

    private weak var contributions: ContributionStore?
    private var cliStatus: GitHubCLI.Status?
    /// Set by a re-check, so a refresh already asking gh doesn't count as having answered it.
    private var cliRecheckPending = false
    private var contributionsLogin: String?
    private var loop: Task<Void, Never>?
    private var sleeper: Task<Void, Never>?
    private var kickPending = false
    private var wakeObserver: NSObjectProtocol?
    private var wakeKick: Task<Void, Never>?
    /// Refreshes in a row that failed because the network was down; they retry sooner, backing off.
    private var offlineAttempts = 0
    /// Bumped whenever the account's data is cleared, so a refresh started for the old account can't store its results.
    private var accountGeneration = 0
    private var subscriptions: Set<AnyCancellable> = []
    private let restCache = RESTCache()
    /// Typical durations by workflow, refreshed about hourly (nil value: no successful runs yet).
    private var typicals: [WorkflowKey: (value: TimeInterval?, fetchedAt: Date)] = [:]
    /// Jobs of finished runs never change, so they're fetched once. Keyed by run id and attempt.
    private var finishedJobs: [String: CIJobSummary] = [:]
    /// The last jobs seen for running runs, kept while the jobs budget skips them.
    private var runningJobs: [Int: CIJobSummary] = [:]
    /// Runs by where they were found, so a target that fails once keeps its previous runs.
    private var runsByTarget: [String: [CIRun]] = [:]
    private var chosenEdited = false

    init(contributions: ContributionStore) {
        self.contributions = contributions
        updateChosen()
        if Self.isDemo {
            loadDemo()
            return
        }
        // Account mismatch depends on whose contributions are shown, which can change at any time.
        contributions.$snapshot
            .map { $0?.login }
            .removeDuplicates()
            .sink { [weak self] login in
                MainActor.assumeIsolated { self?.contributionsLoginChanged(login) }
            }
            .store(in: &subscriptions)
        startLoop()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollAfterWake() }
        }
    }

    /// After `gh auth switch`, Contributions (which read gh's token on each refresh) show the new account, while
    /// Work still holds the old account's token, which keeps working. So when Contributions' account changes and
    /// it came from gh, ask gh again instead of calling it a mismatch.
    private func contributionsLoginChanged(_ login: String?) {
        contributionsLogin = login
        if let login, let contributions, contributions.tokenSource == .ghCLI, contributions.username == nil,
           case .signedIn(let account) = cliStatus, account.login.caseInsensitiveCompare(login) != .orderedSame {
            GitHubCLI.dropCachedToken()
            cliStatus = nil
            cliRecheckPending = true
            setAvailability(.checking)  // not a mismatch (which would switch the panel out of Work mode) while gh is asked
            pollNow()
            return
        }
        updateAvailability()
    }

    /// The network is rarely back the moment the Mac wakes.
    private func pollAfterWake() {
        wakeKick?.cancel()
        wakeKick = Task { [weak self] in
            try? await Task.sleep(for: GitHubClient.wakeDelay)
            guard !Task.isCancelled else { return }
            self?.pollNow()
        }
    }

    // MARK: Derived state

    var sections: PRSections {
        PRSections.make(pullRequests, filters: filters, chosenRepos: chosenRepos)
    }

    /// The single "something is in progress" signal that sets the polling pace: checks or runs executing now
    /// (or just queued). Waiting, long-queued and stuck ones don't count. Phase 3 adds deploys here.
    var isAnythingRunning: Bool {
        let now = Date.now
        return sections.yours.contains { !$0.liveChecks(now: now).isEmpty }
            || (ciRuns ?? []).contains { $0.keepsPollingFast(now: now) }
    }

    /// The CI tab's content, optionally for one repo.
    func ciSummary(repository: String?, now: Date) -> CISummary {
        CISummary.make(ciRuns ?? [], repository: repository, now: now)
    }

    /// The soonest-finishing live run on one of your PRs, for its row's "~1 min left".
    func liveRun(for pr: PullRequest, now: Date) -> CIRun? {
        (ciRuns ?? [])
            .filter { $0.pullRequest == pr.number && $0.repository == pr.repository && $0.isLive(now: now) }
            .min { CISummary.finishOrder($0, now: now) < CISummary.finishOrder($1, now: now) }
    }

    /// Runs that count toward the menu bar's countdown and "+N".
    func inFlight(now: Date) -> [WorkMenuBarState.InFlight] {
        (ciRuns ?? []).filter { $0.isLive(now: now) }.map { .init(kind: .ci, startedAt: $0.startedAt, typical: $0.typical) }
    }

    func menuBarState(now: Date) -> WorkMenuBarState {
        let sections = sections
        return WorkMenuBarState.make(yours: sections.yours, inFlight: inFlight(now: now),
                                     needsYou: sections.reviews.count, finished: finishedAt, now: now)
    }

    /// The glyph after the count in Contributions mode, once Work has data.
    func contributionsGlyph(now: Date) -> ContributionsGlyph? {
        guard showInPanel, availability.isReady, lastUpdated != nil else { return nil }
        let sections = sections
        return ContributionsGlyph.make(yours: sections.yours, reviews: sections.reviews.count,
                                       liveRuns: !inFlight(now: now).isEmpty, now: now)
    }

    /// For the mode switch's red dot.
    var hasFailures: Bool { availability.isReady && sections.hasFailures }

    /// Header subtitle: "3 open pull requests · 2 reviews waiting on you".
    var summary: String { Self.summary(sections) }

    nonisolated static func summary(_ sections: PRSections) -> String {
        let open = sections.yours.count
        var text = open == 1 ? "1 open pull request" : "\(open) open pull requests"
        switch sections.reviews.count {
        case 0: break
        case 1: text += " · 1 review waiting on you"
        case let count: text += " · \(count) reviews waiting on you"
        }
        return text
    }

    /// The regular pace, or sooner (backing off) while the network is down.
    private var pollInterval: Duration {
        if offlineAttempts > 0 { return GitHubClient.offlineRetryDelay(attempt: offlineAttempts - 1) }
        return isAnythingRunning ? Self.fastInterval : Self.slowInterval
    }

    // MARK: Refreshing

    /// Panel opened: ask gh again while Work isn't set up or is turned off for another account (gh's account
    /// may have changed), then refresh data older than ~15 s.
    func refreshIfStale(olderThan seconds: TimeInterval = 15) {
        guard !Self.isDemo, showInPanel else { return }
        if availability == .checking && isLoading { return }  // the first check is still running
        if availability.isMismatch, let contributions, contributions.tokenSource == .ghCLI, contributions.username == nil {
            // Both sides read gh's token; whichever is behind catches up.
            Task { await contributions.refresh() }
        }
        if availability.needsSetup || availability == .checking || availability.isMismatch { return recheck() }
        guard availability.isReady else { return }
        if let lastUpdated, Date.now.timeIntervalSince(lastUpdated) < seconds { return }
        pollNow()
    }

    /// "Check again" (and the refresh button while not set up): look for gh from scratch, in case it was just
    /// installed or moved, then refresh.
    func checkAgain() {
        guard !Self.isDemo else { return }
        GitHubCLI.resetLookup()
        recheck()
    }

    /// Run gh again, keeping where it was found (or that the login shell didn't know it).
    private func recheck() {
        GitHubCLI.dropCachedToken()
        cliStatus = nil
        cliRecheckPending = true
        pollNow()
    }

    /// Refresh now instead of waiting out the current sleep; the next sleep then uses the current pace.
    /// A refresh already in flight is never cancelled; one more follows right after it.
    func pollNow() {
        guard !Self.isDemo else { return }
        kickPending = true
        sleeper?.cancel()
    }

    private func startLoop() {
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                kickPending = false
                await refresh()
                if kickPending { continue }
                let sleeper = Task { [interval = pollInterval] in _ = try? await Task.sleep(for: interval) }
                self.sleeper = sleeper
                await sleeper.value
            }
        }
    }

    /// Fetches pull requests when Work is ready. gh itself only runs when its state is unknown:
    /// at launch, after a re-check (panel opened while not ready, "Check again"), or after a 401.
    func refresh() async {
        guard !Self.isDemo, showInPanel, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }

        do {
            if cliStatus == nil || cliRecheckPending {
                cliRecheckPending = false
                try await updateCLIStatus()
            }
            guard case .signedIn(let account) = cliStatus, availability.isReady else {
                errorMessage = nil
                offlineAttempts = 0
                return
            }
            var warnings: [String]
            do {
                warnings = try await fetch(token: account.token)
            } catch GitHubClient.ClientError.unauthorized {
                // The cached token was revoked or rotated: read gh's token again, once, then report what we find.
                GitHubCLI.dropCachedToken()
                try await updateCLIStatus()
                guard case .signedIn(let account) = cliStatus, availability.isReady else {
                    errorMessage = nil
                    return
                }
                warnings = try await fetch(token: account.token)
            }
            errorMessage = nil
            partialWarning = warnings.isEmpty ? nil : warnings.joined(separator: "\n")
            offlineAttempts = 0
        } catch is AccountChanged {
            // Its results were dropped; the next refresh is already queued.
        } catch {
            errorMessage = Self.message(for: error)
            offlineAttempts = GitHubClient.isOffline(error) ? offlineAttempts + 1 : 0
        }
    }

    /// GitHub's 401 text tells you to update the token in Settings, which is the Contributions token.
    nonisolated static func message(for error: Error) -> String {
        if case GitHubClient.ClientError.unauthorized = error {
            return "GitHub CLI's login was rejected. Run “gh auth login” again."
        }
        return error.localizedDescription
    }

    private func updateCLIStatus() async throws {
        cliStatus = nil
        cliStatus = try await GitHubCLI.status()
        updateAvailability()
    }

    /// A refresh that started for an account that's since been replaced.
    private struct AccountChanged: Error {}

    private func ensureSameAccount(_ generation: Int) throws {
        guard generation == accountGeneration else { throw AccountChanged() }
    }

    /// Returns what errored along the way without failing the whole refresh.
    private func fetch(token: String) async throws -> [String] {
        let generation = accountGeneration
        let client = WorkClient(token: token, cache: restCache)
        let before = Dictionary(sections.yours.map { ($0.id, $0.ci) }, uniquingKeysWith: { a, _ in a })
        let result = try await client.fetchPullRequests(includeInvolved: filters.involves, previous: pullRequests)
        try ensureSameAccount(generation)
        if result.droppedNodes > 0 {
            Self.log.debug("Pull requests: \(result.droppedNodes, privacy: .public) nodes were null or didn't decode")
        }
        pullRequests = result.lists
        noteFinishedChecks(before: before)
        lastUpdated = .now
        var warnings = result.errors.isEmpty ? [] : ["Some pull requests couldn't be loaded: \(result.errors[0])"]

        if repoList.map({ Date.now.timeIntervalSince($0.fetchedAt) > 3600 }) ?? true {
            try await loadRepos(client, generation: generation)
        }
        warnings += try await fetchCI(client, generation: generation)
        return warnings
    }

    /// PRs whose checks were running last time and aren't now get a halo in the menu bar for a while.
    /// Nothing is marked on the first load, since there's no "before".
    private func noteFinishedChecks(before: [URL: CIStatus]) {
        let now = Date.now
        var finished = finishedAt.filter { now.timeIntervalSince($0.value) < WorkMenuBarState.haloDuration }
        for pr in sections.yours where before[pr.id] == .running && pr.ci != .running {
            finished[pr.id] = now
        }
        if finished != finishedAt { finishedAt = finished }
    }

    // MARK: CI

    /// Runs for your PRs' head commits and your chosen repos' default branches, then jobs for the ones shown
    /// and typical durations, each within a per-refresh budget. Unchanged REST responses cost nothing (ETags).
    /// Returns a warning when some (not all) targets failed.
    private func fetchCI(_ client: WorkClient, generation: Int) async throws -> [String] {
        let now = Date.now
        let calendar = Calendar.current
        // A PR that's passed and hasn't changed today has no runs the tab would show.
        let prTargets = sections.yours
            .filter { $0.headSHA != nil && ($0.ci == .running || $0.ci == .failed || calendar.isDateInToday($0.updatedAt)) }
            .prefix(Self.pullRequestRunsLimit)
        let repoTargets = chosenRepos.compactMap { repo in branch(for: repo).map { (repo, $0) } }

        let results = await withTaskGroup(of: (String, Result<[CIRun], Error>).self) { group in
            for pr in prTargets {
                guard let sha = pr.headSHA else { continue }
                group.addTask {
                    let result = await captured { try await client.runs(repository: pr.repository, headSHA: sha, pullRequest: pr.number) }
                    return ("\(pr.repository)@\(sha)", result)
                }
            }
            for (repo, branch) in repoTargets {
                group.addTask {
                    let result = await captured { try await client.runs(repository: repo, branch: branch) }
                    return ("\(repo)#\(branch)", result)
                }
            }
            var all: [(String, Result<[CIRun], Error>)] = []
            for await result in group { all.append(result) }
            return all
        }

        var byTarget: [String: [CIRun]] = [:]
        var failures: [Error] = []
        for (key, result) in results {
            switch result {
            case .success(let runs): byTarget[key] = runs
            case .failure(GitHubClient.ClientError.unauthorized): throw GitHubClient.ClientError.unauthorized
            case .failure(let error):
                failures.append(error)
                if let previous = runsByTarget[key] { byTarget[key] = previous }  // keep what we had
            }
        }
        // Nothing came back at all (offline, rate limited): keep showing the last runs and report it.
        if !results.isEmpty, failures.count == results.count, let first = failures.first { throw first }
        try ensureSameAccount(generation)
        runsByTarget = byTarget

        // One entry per run; a run found through a PR keeps its PR number.
        var runs: [Int: CIRun] = [:]
        for run in byTarget.values.joined() where runs[run.id]?.pullRequest == nil {
            runs[run.id] = run
        }
        var list = Array(runs.values)
        try await attachJobs(&list, client: client, now: now)
        try await attachTypicals(&list, client: client, now: now)
        try ensureSameAccount(generation)
        ciRuns = list
        guard let failure = failures.first else { return [] }
        return ["Some CI runs couldn't be loaded: \(Self.message(for: failure))"]
    }

    private func attachJobs(_ runs: inout [CIRun], client: WorkClient, now: Date) async throws {
        func key(_ run: CIRun) -> String { "\(run.id)/\(run.attempt)" }
        let startOfDay = Calendar.current.startOfDay(for: now)
        for index in runs.indices {
            if let cached = finishedJobs[key(runs[index])] {
                runs[index].jobs = cached
            } else if runs[index].state == .running {
                runs[index].jobs = runningJobs[runs[index].id]
            }
        }
        // Failures seen for the first time (and cancellations that might be one) before running runs,
        // soonest-finishing first: their step changes the most.
        let unseenFailures = runs.filter {
            $0.startedAt >= startOfDay && $0.jobs == nil && ($0.isFailure || $0.mightBeFailure)
        }
        let running = runs.filter { $0.isLive(now: now) }
            .sorted { CISummary.finishOrder($0, now: now) < CISummary.finishOrder($1, now: now) }
        let wanted = Array((unseenFailures + running).prefix(Self.jobsBudget))

        let fetched = await withTaskGroup(of: (Int, Result<[CIJob], Error>).self) { group in
            for run in wanted {
                group.addTask { (run.id, await captured { try await client.jobs(repository: run.repository, runID: run.id) }) }
            }
            var all: [Int: Result<[CIJob], Error>] = [:]
            for await (id, result) in group { all[id] = result }
            return all
        }
        for index in runs.indices {
            guard let result = fetched[runs[index].id] else { continue }
            switch result {
            case .success(let jobs):
                let summary = CIJobSummary.make(jobs)
                runs[index].jobs = summary
                if case .completed = runs[index].state { finishedJobs[key(runs[index])] = summary }
                else { runningJobs[runs[index].id] = summary }
            case .failure(GitHubClient.ClientError.unauthorized): throw GitHubClient.ClientError.unauthorized
            case .failure: break  // the row shows without job details this time
            }
        }
        // Forget runs that are no longer listed.
        let keys = Set(runs.map(key)), ids = Set(runs.map(\.id))
        finishedJobs = finishedJobs.filter { keys.contains($0.key) }
        runningJobs = runningJobs.filter { ids.contains($0.key) }
    }

    private func attachTypicals(_ runs: inout [CIRun], client: WorkClient, now: Date) async throws {
        // Workflows with live runs first: their countdown needs the estimate.
        var seen = Set<WorkflowKey>()
        let ordered = (runs.filter { $0.isLive(now: now) } + runs.filter { !$0.isLive(now: now) })
            .map(\.workflow).filter { seen.insert($0).inserted }
        let due = ordered.filter { typicals[$0].map { now.timeIntervalSince($0.fetchedAt) > 3600 } ?? true }
            .prefix(Self.estimatesBudget)

        let fetched = await withTaskGroup(of: (WorkflowKey, Result<TimeInterval?, Error>).self) { group in
            for workflow in due {
                group.addTask { (workflow, await captured { try await client.typicalDuration(workflow) }) }
            }
            var all: [(WorkflowKey, Result<TimeInterval?, Error>)] = []
            for await result in group { all.append(result) }
            return all
        }
        for (workflow, result) in fetched {
            switch result {
            case .success(let value): typicals[workflow] = (value, now)
            case .failure(GitHubClient.ClientError.unauthorized): throw GitHubClient.ClientError.unauthorized
            case .failure: break  // try again next refresh
            }
        }
        for index in runs.indices {
            runs[index].typical = typicals[runs[index].workflow]?.value
        }
    }

    // MARK: Chosen repos

    private func branch(for repo: String) -> String? {
        repoList?.repos.first { $0.nameWithOwner.caseInsensitiveCompare(repo) == .orderedSame }?.defaultBranch
            ?? ChosenRepos.savedBranches()[repo]
    }

    /// Saved choice if there is one, else the suggestion from the repo list.
    private func updateChosen() {
        guard !Self.isDemo else { return }
        let next: [String]
        if let saved = ChosenRepos.saved() {
            next = saved
            chosenAreCustom = true
        } else {
            next = repoList.map { ChosenRepos.defaultChoice($0.repos, now: .now) } ?? []
            chosenAreCustom = false
        }
        if next != chosenRepos { chosenRepos = next }
    }

    func isChosen(_ repo: String) -> Bool {
        chosenRepos.contains { $0.caseInsensitiveCompare(repo) == .orderedSame }
    }

    /// Picker checkbox. Saves the whole list (and default branches) from the first edit on.
    func setChosen(_ repo: String, _ chosen: Bool) {
        var list = chosenRepos.filter { $0.caseInsensitiveCompare(repo) != .orderedSame }
        if chosen { list.append(repo) }
        chosenRepos = list
        chosenAreCustom = true
        chosenEdited = true
        guard !Self.isDemo else { return }
        let branches = Dictionary(list.compactMap { repo in branch(for: repo).map { (repo, $0) } }, uniquingKeysWith: { a, _ in a })
        ChosenRepos.save(list, branches: branches)
    }

    /// The picker closed: refresh CI if the choice changed.
    func finishChoosingRepos() {
        if chosenEdited { pollNow() }
        chosenEdited = false
    }

    /// The picker opened: load the repo list if it's missing or more than a few minutes old.
    func loadReposIfNeeded(maxAge: TimeInterval = 300) {
        guard !Self.isDemo, !isLoadingRepos, case .signedIn(let account) = cliStatus, availability.isReady else { return }
        if let repoList, Date.now.timeIntervalSince(repoList.fetchedAt) < maxAge { return }
        let generation = accountGeneration
        Task { try? await loadRepos(WorkClient(token: account.token, cache: restCache), generation: generation) }
    }

    /// A failure keeps the previous list; only a rejected token is passed on.
    private func loadRepos(_ client: WorkClient, generation: Int) async throws {
        isLoadingRepos = true
        defer { isLoadingRepos = false }
        do {
            let list = try await client.repositories()
            try ensureSameAccount(generation)
            repoList = list
            repoError = nil
            updateChosen()
        } catch GitHubClient.ClientError.unauthorized {
            throw GitHubClient.ClientError.unauthorized
        } catch is AccountChanged {
            throw AccountChanged()
        } catch {
            repoError = Self.message(for: error)
        }
    }

    private func updateAvailability() {
        guard let cliStatus else { return }
        if case .timedOut(let path) = cliStatus { ghTimedOutPath = path } else if ghTimedOutPath != nil { ghTimedOutPath = nil }
        setAvailability(WorkAvailability.resolve(cliStatus, contributionsLogin: contributionsLogin))
    }

    private func setAvailability(_ next: WorkAvailability) {
        guard next != availability else { return }
        let previous = availability
        availability = next
        // Leaving "ready" (signed out, another account, or re-checking after `gh auth switch`): the old account's
        // PRs and runs must never show under the new one, not even until the next poll replaces them.
        if previous.isReady { clearAccountData() }
        // Work just got turned off for another account: don't leave the panel (or menu bar) in Work mode.
        if next.isMismatch, UserDefaults.standard.string(forKey: PanelMode.key) == PanelMode.work.rawValue {
            UserDefaults.standard.set(PanelMode.contributions.rawValue, forKey: PanelMode.key)
        }
        if next.isReady && !previous.isReady && !isLoading { pollNow() }
    }

    private func clearAccountData() {
        accountGeneration += 1
        pullRequests = PullRequestLists()
        ciRuns = nil
        lastUpdated = nil
        errorMessage = nil
        partialWarning = nil
        finishedAt = [:]
        repoList = nil
        repoError = nil
        runsByTarget = [:]
        finishedJobs = [:]
        runningJobs = [:]
        typicals = [:]
        restCache.removeAll()
        updateChosen()
    }

    func resetFilters() { filters = .defaults }

    // MARK: Demo

    private func loadDemo() {
        switch Self.demo {
        case "signed-out": availability = .ghSignedOut(path: "/opt/homebrew/bin/gh")
        case "mismatch": availability = .accountMismatch(ghLogin: "mona")
        default: availability = .ready("mona")
        }
        let now = Date.now
        pullRequests = DemoData.pullRequests(now: now)
        ciRuns = DemoData.ciRuns(now: now)
        repoList = DemoData.repos(now: now)
        chosenRepos = ["acme/api", "acme/web", "mona/contribbar"]
        chosenAreCustom = true
        lastUpdated = now
    }
}

/// Sample data matching `Main.dc.html` and `Filters.dc.html`. Names are fake.
enum DemoData {
    static func pullRequests(now: Date) -> PullRequestLists {
        func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        func url(_ repo: String, _ number: Int) -> URL { URL(string: "https://github.com/\(repo)/pull/\(number)")! }
        func checks(passed: Int, failed: [String] = [], running: [String] = [], repo: String) -> [PRCheck] {
            let log = URL(string: "https://github.com/\(repo)/actions")
            return failed.map { PRCheck(name: $0, state: .failed, url: log, startedAt: ago(20), completedAt: ago(14)) }
                + running.map { PRCheck(name: $0, state: .running, url: log, startedAt: ago(2), completedAt: nil, isInProgress: true) }
                + (0..<passed).map { PRCheck(name: "check \($0)", state: .passed, url: log, startedAt: ago(30), completedAt: ago(25)) }
        }
        func pr(_ repo: String, _ number: Int, _ title: String, author: String, draft: Bool = false, created: Double,
                updated: Double, decision: ReviewDecision?, adds: Int = 0, dels: Int = 0, checks: [PRCheck],
                requested: Double? = nil) -> PullRequest {
            PullRequest(number: number, title: title, url: url(repo, number), isDraft: draft, createdAt: ago(created),
                        updatedAt: ago(updated), repository: repo, author: author, reviewDecision: decision,
                        mergeable: .mergeable, additions: adds, deletions: dels, checks: checks, checkCount: checks.count,
                        rollupState: nil, reviewRequestedAt: requested.map(ago))
        }

        let authored = [
            pr("mona/contribbar", 42, "Retry transient GraphQL failures with backoff", author: "mona", created: 3000,
               updated: 12, decision: .changesRequested,
               checks: checks(passed: 7, failed: ["test (macos-26)", "lint"], repo: "mona/contribbar")),
            pr("mona/contribbar", 45, "Show a CI status dot in the menu bar", author: "mona", created: 600, updated: 3,
               decision: .reviewRequired, checks: checks(passed: 3, running: ["build"], repo: "mona/contribbar")),
            pr("acme/api", 318, "Bump swift-tools-version to 6.2", author: "mona", created: 1500, updated: 60,
               decision: .approved, checks: checks(passed: 14, repo: "acme/api")),
            pr("mona/contribbar", 47, "Draft: Deploys tab", author: "mona", draft: true, created: 200, updated: 90,
               decision: .reviewRequired, checks: []),
        ]
        let direct = [
            pr("acme/web", 1204, "Cache contribution snapshots on disk", author: "dkim", created: 4000, updated: 240,
               decision: .reviewRequired, adds: 212, dels: 48, checks: checks(passed: 6, running: ["e2e"], repo: "acme/web"),
               requested: 2 * 24 * 60 + 30),
            pr("acme/web", 1211, "Fix popover clipping on external displays", author: "lena", created: 400, updated: 50,
               decision: .reviewRequired, adds: 9, dels: 3, checks: checks(passed: 8, repo: "acme/web"), requested: 5 * 60),
        ]
        let teamOnly = (1...6).map { index in
            pr("acme/platform", 880 + index, "Team review request \(index)", author: "octo\(index)", created: Double(600 * index),
               updated: Double(60 * index), decision: .reviewRequired, adds: 10 * index, dels: index,
               checks: checks(passed: 4, repo: "acme/platform"), requested: Double(300 * index))
        }
        let involved = [
            pr("acme/web", 1190, "Move settings into a sheet", author: "lena", created: 9000, updated: 180,
               decision: .approved, adds: 120, dels: 64, checks: checks(passed: 8, repo: "acme/web")),
        ]
        return PullRequestLists(authored: authored, assigned: [], directReviewRequests: direct,
                                allReviewRequests: direct + teamOnly, involved: involved)
    }
}

/// `Result(catching:)` for async work.
private func captured<T>(_ operation: () async throws -> T) async -> Result<T, Error> {
    do { return .success(try await operation()) } catch { return .failure(error) }
}

/// CI runs matching `CI.dc.html` and repos matching `Repos.dc.html`.
extension DemoData {
    static func ciRuns(now: Date) -> [CIRun] {
        func ago(_ seconds: Double) -> Date { now.addingTimeInterval(-seconds) }
        // Finished runs must have started today to count, even just after midnight.
        let sinceMidnight = now.timeIntervalSince(Calendar.current.startOfDay(for: now))
        func run(_ id: Int, _ repo: String, workflow: Int, _ name: String, branch: String, sha: String = "a3f9c21e0b",
                 state: CIRun.State, started: Double, typical: TimeInterval, pr: Int? = nil, jobs: CIJobSummary? = nil) -> CIRun {
            let started = state == .running || state == .queued ? started : min(started, max(sinceMidnight - 60, 1))
            return CIRun(id: id, attempt: 1, repository: repo, workflowID: workflow, workflowName: name, branch: branch,
                  headSHA: sha, state: state, createdAt: ago(started), startedAt: ago(started),
                  updatedAt: ago(state == .running || state == .queued ? 0 : max(started - typical, 0)),
                  url: URL(string: "https://github.com/\(repo)/actions/runs/\(id)")!, pullRequest: pr, jobs: jobs,
                  typical: typical)
        }
        // Typicals: CI 4m 05s, Release 5m 10s, Lint 45s, so "Typical build" is 4m 05s.
        let shown = [
            run(1, "mona/contribbar", workflow: 1, "CI", branch: "feat/menu-bar-dot", state: .running, started: 192,
                typical: 245, pr: 45,
                jobs: CIJobSummary(jobName: "build-and-test", stepName: "test (macos-26)", stepIndex: 6, stepCount: 9)),
            run(2, "acme/api", workflow: 2, "Release", branch: "main", state: .running, started: 380, typical: 310,
                jobs: CIJobSummary(jobName: "publish", stepName: "notarize")),
            run(3, "acme/web", workflow: 3, "Lint", branch: "lena/popover-fix", state: .queued, started: 41, typical: 45, pr: 1211),
            run(4, "mona/contribbar", workflow: 1, "CI", branch: "fix/retry-backoff", state: .completed(conclusion: "failure"),
                started: 18 * 60 + 245, typical: 245, pr: 42,
                jobs: CIJobSummary(jobName: "test", stepName: "GitHubClientTests",
                                   logURL: URL(string: "https://github.com/mona/contribbar/actions/runs/4/job/1"), hasFailedJob: true)),
        ]
        // 19 earlier green runs today, so "Failed today" reads 1 of 23.
        let earlier = (0..<19).map { index in
            run(100 + index, index.isMultiple(of: 2) ? "acme/api" : "acme/web", workflow: 1 + index % 3,
                ["CI", "Release", "Lint"][index % 3], branch: "main", state: .completed(conclusion: "success"),
                started: Double(25 + index * 4) * 60, typical: [245, 310, 45][index % 3])
        }
        return shown + earlier
    }

    static func repos(now: Date) -> RepoList {
        func repo(_ name: String, _ pushed: TimeInterval, actions: Bool = true, deploys: Bool = false) -> RepoInfo {
            RepoInfo(nameWithOwner: name, pushedAt: now.addingTimeInterval(-pushed), defaultBranch: "main",
                     hasWorkflows: actions, hasDeployments: deploys)
        }
        let hour = 3600.0, day = 86_400.0
        var repos = [
            repo("mona/contribbar", 12 * 60),
            repo("acme/web", 22 * 60, deploys: true),
            repo("acme/api", 2 * hour, deploys: true),
            repo("acme/infra", 1 * day, deploys: true),
            repo("acme/docs", 3 * day),
            repo("mona/dotfiles", 5 * day, actions: false),
            repo("mona/notes", 14 * day, actions: false),
        ]
        repos += (1...140).map { repo("acme/service-\($0)", Double(20 + $0) * day, actions: $0.isMultiple(of: 3)) }
        return RepoList(repos: repos, totalCount: 147, fetchedAt: now)
    }
}
