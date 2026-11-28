import AppKit
import SwiftUI

/// The Deploys tab: each chosen repo's environments, what's deployed where and how far behind the default branch
/// it is, deploys in progress with an estimate, and deploys waiting for an approval. Read-only: links open GitHub.
struct DeploysView: View {
    static let repoFilterKey = "deploysRepoFilter"

    @EnvironmentObject private var work: WorkStore
    @AppStorage(DeploysView.repoFilterKey) private var repoFilter = ""
    /// Opens Settings' repo picker.
    let chooseRepos: () -> Void

    var body: some View {
        if let repos = work.deployRepos {
            let summary = work.deploySummary(repository: DeployRepoMenu.effective(repoFilter, repos: repos))
            if summary.repos.isEmpty {
                empty
            } else {
                // Ticks once a second only while a deploy is moving; otherwise once a minute for "waiting 14m".
                let moving = summary.repos.contains { $0.environments.contains { [.inProgress, .queued].contains($0.phase) } }
                TimelineView(.periodic(from: .now, by: moving ? 1 : 60)) { context in
                    content(summary, now: context.date)
                }
            }
        } else if let error = work.deployError ?? (work.isLoading ? nil : work.errorMessage) {
            MessageView(symbol: "exclamationmark.triangle", message: error) {
                Button("Try again") { work.pollNow() }
                    .buttonStyle(.glass)
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private var empty: some View {
        let noneChosen = work.chosenRepos.isEmpty
        MessageView(
            symbol: "shippingbox",
            message: noneChosen ? "No repos chosen" : "None of your chosen repos have deployments",
            detail: noneChosen ? "Choose the repos whose deploys you want to watch." : "Deployments to their environments show up here."
        ) {
            Button("Choose repos…", action: chooseRepos)
                .buttonStyle(.glass)
                .disabled(!work.availability.isReady)
        }
    }

    private func content(_ summary: DeploySummary, now: Date) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(summary.repos.enumerated()), id: \.element.id) { index, repo in
                    RepoHeader(repo: repo)
                        .padding(.top, index == 0 ? 0 : 6)
                    ForEach(repo.environments) { environment in
                        DeployRow(environment: environment, branch: repo.defaultBranch ?? "main", now: now)
                    }
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
    }
}

/// The Deploys tab's right-hand control: All repos, then each repo with deployments.
struct DeployRepoMenu: View {
    @EnvironmentObject private var work: WorkStore
    @AppStorage(DeploysView.repoFilterKey) private var repoFilter = ""

    /// A saved repo that no longer has deployments falls back to all repos.
    static func effective(_ filter: String, repos: [DeployRepo]) -> String? {
        filter.isEmpty || !DeploySummary.repositories(repos).contains(filter) ? nil : filter
    }

    var body: some View {
        let repos = work.deployRepos ?? []
        let selected = Self.effective(repoFilter, repos: repos)
        Menu {
            Picker("Repository", selection: Binding(get: { selected ?? "" }, set: { repoFilter = $0 })) {
                Text("All repos").tag("")
                Divider()
                ForEach(DeploySummary.repositories(repos), id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Text(selected ?? "All repos")
        }
        .menuIndicator(.visible)
        .fixedSize()
        .help("Show deploys from one repo")
    }
}

// MARK: - Rows

/// "ACME/API ……… main @ 9d1e0aa"
private struct RepoHeader: View {
    let repo: DeployRepo

    var body: some View {
        HStack(spacing: 6) {
            Text(repo.repository.uppercased())
                .font(.system(size: 11, weight: .semibold))
                .tracking(0.44)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let branch = repo.defaultBranch, let head = repo.headSHA {
                Text("\(branch) @ \(Text(String(head.prefix(7))).font(.system(size: 11, design: .monospaced)))")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .accessibilityLabel("\(branch) at \(String(head.prefix(7)))")
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 8)
        .frame(height: 18)
    }
}

private struct DeployRow: View {
    let environment: DeployEnvironment
    let branch: String
    let now: Date
    @State private var hovering = false

    private static let approvalBlue = Color(nsColor: WorkMenuBarIcon.needsYou)
    private var phase: DeployEnvironment.Phase { environment.phase }

    var body: some View {
        HStack(spacing: 10) {
            Button {
                NSWorkspace.shared.open(environment.url)
            } label: {
                HStack(spacing: 10) {
                    Text(environment.name)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(width: 84, alignment: .leading)
                    statusIcon
                    VStack(alignment: .leading, spacing: 1) {
                        title
                            .font(.system(size: 13))
                        Text(meta)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .truncationMode(.tail)
                    Spacer(minLength: 0)
                    if phase != .waitingForYou {
                        trailing
                            .frame(width: 180, alignment: .trailing)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(phase == .waitingForYou || phase == .waitingForApproval ? "Open the waiting run on GitHub" : "Open this deploy on GitHub")

            if phase == .waitingForYou {
                Button {
                    NSWorkspace.shared.open(environment.url)
                } label: {
                    HStack(spacing: 4) {
                        Text("Review on GitHub")
                        Image(systemName: "arrow.up.right").font(.system(size: 8, weight: .semibold))
                    }
                    .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.glassProminent)
                .controlSize(.small)
                .help("Approve or reject this deploy on GitHub")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 42)
        .background(background, in: .rect(cornerRadius: 8))
        .overlay {
            if phase == .waitingForYou {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Self.approvalBlue.opacity(0.4), lineWidth: 1)
            }
        }
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
    }

    private var background: AnyShapeStyle {
        if phase == .waitingForYou { return AnyShapeStyle(Self.approvalBlue.opacity(hovering ? 0.18 : 0.12)) }
        return AnyShapeStyle(.primary.opacity(hovering ? 0.07 : 0))
    }

    private var shortSHA: String { environment.sha.map { String($0.prefix(7)) } ?? "" }

    private func mono(_ text: String) -> Text {
        Text(text).font(.system(size: 12, design: .monospaced))
    }

    @ViewBuilder private var title: some View {
        switch phase {
        case .deployed:
            Text("\(mono(shortSHA)) deployed \(RelativeAge.string(from: deployedAt, now: now))")
        case .inProgress:
            Text("Deploying \(mono(shortSHA))")
        case .queued:
            Text("Queued \(mono(shortSHA))")
        case .waitingForYou:
            Text("Waiting for \(Text("your").fontWeight(.semibold)) approval")
        case .waitingForApproval:
            Text("Waiting for approval")
        case .failed:
            Text("\(mono(shortSHA)) failed to deploy")
        case .inactive:
            Text("\(mono(shortSHA)) · inactive")
        }
    }

    private var deployedAt: Date {
        environment.deployment.map { $0.statusAt ?? $0.createdAt } ?? now
    }

    /// "via release.yml · by @mona", "via deploy-staging.yml · started 1m 20s ago", "7c2e119 · release.yml · waiting 14m".
    private var meta: String {
        let via = environment.workflowFile.map { "via \($0)" }
        let by = environment.deployment?.creator.map { "by @\($0)" }
        var parts: [String?]
        switch phase {
        case .deployed:
            parts = [via, by]
        case .inProgress:
            parts = [via, environment.startedAt.map { "started \(RunEstimate.duration(now.timeIntervalSince($0))) ago" }]
        case .queued:
            parts = [via, by, environment.deployment.map { "queued \(RelativeAge.string(from: $0.createdAt, now: now))" }]
        case .waitingForYou, .waitingForApproval:
            parts = [shortSHA, environment.workflowFile, environment.waitingSince.map { "waiting \(Self.waited(now.timeIntervalSince($0)))" }]
        case .failed, .inactive:
            parts = [via, by, environment.deployment.map { RelativeAge.string(from: $0.statusAt ?? $0.createdAt, now: now) }]
        }
        return parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// "Needs @lena or acme/ops", "Needs @lena, @kim +2".
    static func needs(_ reviewers: [String]) -> String {
        switch reviewers.count {
        case 0: "Waiting on a reviewer"
        case 1, 2: "Needs \(reviewers.joined(separator: " or "))"
        default: "Needs \(reviewers.prefix(2).joined(separator: ", ")) +\(reviewers.count - 2)"
        }
    }

    /// "14m", "2h 05m", "3d".
    static func waited(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        if s < 60 { return "under a minute" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86_400 { return "\(s / 3600)h \(String(format: "%02d", s % 3600 / 60))m" }
        return "\(s / 86_400)d"
    }

    @ViewBuilder private var statusIcon: some View {
        Group {
            switch phase {
            case .deployed:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.white, StatusTone.success.fill)
                    .accessibilityLabel("Deployed")
            case .inProgress:
                if environment.isLive(now: now) {
                    RunningRing(color: StatusTone.running.fill)
                        .padding(2)
                        .accessibilityLabel("Deploying")
                } else {
                    RingIcon(color: StatusTone.running.fill)  // in progress for hours: probably stuck, so it doesn't spin
                        .accessibilityLabel("Deploying")
                }
            case .queued:
                Image(systemName: "circle.dashed")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Queued")
            case .waitingForYou, .waitingForApproval:
                Image(systemName: "pause.circle")
                    .foregroundStyle(Self.approvalBlue)
                    .accessibilityLabel("Waiting for approval")
            case .failed:
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.white, StatusTone.failure.fill)
                    .accessibilityLabel("Failed")
            case .inactive:
                Image(systemName: "circle")
                    .foregroundStyle(.tertiary)
                    .accessibilityLabel("Inactive")
            }
        }
        .font(.system(size: 16))
        .frame(width: 16, height: 16)
    }

    /// Drift dots, the progress bar, or a short status.
    @ViewBuilder private var trailing: some View {
        switch phase {
        case .deployed:
            if let ahead = environment.aheadBy {
                if ahead == 0 {
                    HStack(spacing: 6) {
                        Circle().fill(StatusTone.success.fill).frame(width: 8, height: 8)
                        label(DeployDrift.text(0, branch: branch))
                    }
                } else {
                    DriftDots(aheadBy: ahead, branch: branch)
                }
            }
        case .inProgress:
            progress
        case .queued:
            label("Waiting to start · \(RunEstimate.clock(now.timeIntervalSince(environment.deployment?.createdAt ?? now)))")
        case .waitingForApproval:
            let reviewers = environment.activeApproval?.reviewers ?? []
            label(Self.needs(reviewers))
        case .failed:
            Text("Deploy failed")
                .font(.system(size: 11))
                .foregroundStyle(StatusTone.failure.text)
        case .waitingForYou, .inactive:
            EmptyView()
        }
    }

    /// As in the CI tab: "~40 s left · migrate", "1m 10s over usual", or the time so far without history.
    @ViewBuilder private var progress: some View {
        let estimate = RunEstimate.progress(elapsed: now.timeIntervalSince(environment.startedAt ?? now), typical: environment.run?.typical)
        VStack(alignment: .trailing, spacing: 5) {
            switch estimate {
            case .remaining(_, let fraction): ProgressBar(fraction: fraction, striped: false)
            case .over: ProgressBar(fraction: 1, striped: true)
            case .elapsed: EmptyView()
            }
            let lead: Text = switch estimate {
            case .remaining(let left, _): Text(RunEstimate.remainingLabel(left)).fontWeight(.semibold).foregroundStyle(.primary)
            case .over(let over): Text(RunEstimate.overLabel(over)).fontWeight(.semibold).foregroundStyle(StatusTone.running.text)
            case .elapsed(let elapsed): Text("\(Text(RunEstimate.duration(elapsed)).fontWeight(.semibold).foregroundStyle(.primary)) elapsed")
            }
            HStack(spacing: 0) {
                lead.layoutPriority(1)
                if let step = environment.run?.jobs?.stepName ?? environment.run?.jobs?.jobName {
                    Text(" · \(step)").truncationMode(.tail)
                }
            }
            .font(.system(size: 11))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }
}

/// ●—○○○○○○ "main is 6 commits ahead": the deployed commit, then one hollow dot per commit since (at most six).
private struct DriftDots: View {
    let aheadBy: Int
    let branch: String

    private static let amber = StatusTone.running.fill

    var body: some View {
        VStack(alignment: .trailing, spacing: 5) {
            HStack(spacing: 3) {
                Circle().fill(StatusTone.success.fill).frame(width: 8, height: 8)
                Capsule().fill(.tertiary).frame(width: 10, height: 1.5)
                ForEach(0..<DeployDrift.hollowDots(aheadBy), id: \.self) { _ in
                    Circle().strokeBorder(Self.amber, lineWidth: 1.5).frame(width: 8, height: 8)
                }
                if DeployDrift.overflows(aheadBy) {
                    Text("+")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(StatusTone.running.text)
                }
            }
            .accessibilityHidden(true)
            Text(DeployDrift.text(aheadBy, branch: branch))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(StatusTone.running.text)
                .monospacedDigit()
                .lineLimit(1)
        }
    }
}
