import AppKit
import SwiftUI

/// The CI tab: running, queued and today's failed workflow runs on your PRs and chosen repos' default branches,
/// with an estimate of how long each running one has left.
struct CIView: View {
    static let repoFilterKey = "ciRepoFilter"

    @EnvironmentObject private var work: WorkStore
    @AppStorage(CIView.repoFilterKey) private var repoFilter = ""

    var body: some View {
        if let runs = work.ciRuns {
            // Ticks once a second only while something's in progress, for the time labels.
            let ticking = runs.contains(where: \.isActive)
            TimelineView(.periodic(from: .now, by: ticking ? 1 : 3600)) { context in
                content(work.ciSummary(repository: CIRepoMenu.effective(repoFilter, runs: runs), now: context.date),
                        now: context.date)
            }
        } else if let error = work.errorMessage, !work.isLoading {
            MessageView(symbol: "exclamationmark.triangle", message: error) {
                Button("Try again") { work.pollNow() }
                    .buttonStyle(.glass)
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private func content(_ summary: CISummary, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                StatTile(title: "Running", value: "\(summary.running)") {
                    RingIcon(color: StatusTone.running.fill)
                }
                StatTile(title: "Queued", value: "\(summary.queued)") {
                    Image(systemName: "circle.dashed").foregroundStyle(.secondary)
                }
                StatTile(title: "Failed today", value: "\(summary.failedToday) of \(summary.startedToday)") {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.white, StatusTone.failure.fill)
                }
                StatTile(title: "Typical build", value: summary.typicalBuild.map(RunEstimate.duration) ?? "–") {
                    Image(systemName: "clock").foregroundStyle(StatusTone.success.fill)
                }
            }

            if summary.isEmpty {
                MessageView(
                    symbol: "checkmark.circle",
                    message: "Nothing running",
                    detail: "Runs on your pull requests and chosen repos show up here."
                ) { EmptyView() }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(summary.rows) { CIRunRow(run: $0, now: now) }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
    }
}

/// The CI tab's right-hand control: All repos, then each repo with a run.
struct CIRepoMenu: View {
    @EnvironmentObject private var work: WorkStore
    @AppStorage(CIView.repoFilterKey) private var repoFilter = ""

    /// A saved repo that no longer has runs falls back to all repos.
    static func effective(_ filter: String, runs: [CIRun]) -> String? {
        filter.isEmpty || !runs.contains(where: { $0.repository == filter }) ? nil : filter
    }

    var body: some View {
        let runs = work.ciRuns ?? []
        let selected = Self.effective(repoFilter, runs: runs)
        Menu {
            Picker("Repository", selection: Binding(get: { selected ?? "" }, set: { repoFilter = $0 })) {
                Text("All repos").tag("")
                Divider()
                ForEach(CISummary.repositories(runs), id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Text(selected ?? "All repos")
        }
        .menuIndicator(.visible)
        .fixedSize()
        .help("Show runs from one repo")
    }
}

// MARK: - Rows

private struct CIRunRow: View {
    let run: CIRun
    let now: Date
    @State private var hovering = false

    private var failed: Bool { run.isFailure }

    var body: some View {
        HStack(spacing: 10) {
            Button {
                NSWorkspace.shared.open(run.url)
            } label: {
                HStack(spacing: 10) {
                    statusIcon
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(.system(size: 13, weight: .medium))
                        Text(meta)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .truncationMode(.tail)
                    Spacer(minLength: 0)
                    if failed {
                        Text(failureText)
                            .font(.system(size: 11))
                            .foregroundStyle(StatusTone.failure.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: run.jobs?.logURL == nil ? 190 : 140, alignment: .trailing)
                    } else {
                        progress
                            .frame(width: 190, alignment: .leading)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Open this run on GitHub")

            if failed, let log = run.jobs?.logURL {
                Button {
                    NSWorkspace.shared.open(log)
                } label: {
                    HStack(spacing: 3) {
                        Text("Log")
                        Image(systemName: "arrow.up.right").font(.system(size: 8, weight: .semibold))
                    }
                    .font(.system(size: 11))
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                .help("Open the failed job's log")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 44)
        .background(background, in: .rect(cornerRadius: 8))
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
    }

    private var background: AnyShapeStyle {
        if failed { return AnyShapeStyle(StatusTone.failure.fill.opacity(hovering ? 0.12 : 0.07)) }
        return AnyShapeStyle(.primary.opacity(hovering ? 0.07 : 0))
    }

    /// "CI · build-and-test": the workflow, then the job running now (or the one that failed).
    private var title: String {
        guard let job = run.jobs?.jobName, job != run.workflowName else { return run.workflowName }
        return "\(run.workflowName) · \(job)"
    }

    /// "mona/contribbar · feat/menu-bar-dot · #45", or the commit when it isn't a PR's.
    private var meta: String {
        var parts = [run.repository]
        if let branch = run.branch { parts.append(branch) }
        parts.append(run.pullRequest.map { "#\($0)" } ?? String(run.headSHA.prefix(7)))
        if failed { parts.append(RelativeAge.string(from: run.updatedAt, now: now)) }
        return parts.joined(separator: " · ")
    }

    /// "test › GitHubClientTests": the failed job and step.
    private var failureText: String {
        guard let jobs = run.jobs, let job = jobs.jobName else { return "Failed" }
        return jobs.stepName.map { "\(job) › \($0)" } ?? job
    }

    @ViewBuilder private var statusIcon: some View {
        Group {
            if failed {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.white, StatusTone.failure.fill)
                    .accessibilityLabel("Failed")
            } else if run.isLive(now: now) {
                RunningRing(color: StatusTone.running.fill)
                    .padding(2)
                    .accessibilityLabel("Running")
            } else if run.state == .running {
                RingIcon(color: StatusTone.running.fill)  // in progress for hours: probably stuck, so it doesn't spin
                    .accessibilityLabel("Running")
            } else {
                Image(systemName: "circle.dashed")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(run.state == .waiting ? "Waiting" : "Queued")
            }
        }
        .font(.system(size: 16))
        .frame(width: 16, height: 16)
    }

    @ViewBuilder private var progress: some View {
        switch run.state {
        case .running:
            let estimate = RunEstimate.progress(elapsed: now.timeIntervalSince(run.startedAt), typical: run.typical)
            VStack(alignment: .leading, spacing: 5) {
                switch estimate {
                case .remaining(_, let fraction): ProgressBar(fraction: fraction, striped: false)
                case .over: ProgressBar(fraction: 1, striped: true)
                case .elapsed: EmptyView()
                }
                progressLabel(estimate)
            }
        case .queued:
            plainLabel("Waiting for a runner · \(RunEstimate.clock(now.timeIntervalSince(run.createdAt)))")
        case .waiting:
            plainLabel("Waiting for approval · \(RunEstimate.clock(now.timeIntervalSince(run.createdAt)))")
        case .completed:
            plainLabel("Finished")
        }
    }

    /// "~53 s left · test (macos-26) · step 6/9": the step name gives way first, so the time and count stay.
    private func progressLabel(_ estimate: RunEstimate.Progress) -> some View {
        let lead: Text = switch estimate {
        case .remaining(let left, _): Text(RunEstimate.remainingLabel(left)).fontWeight(.semibold).foregroundStyle(.primary)
        case .over(let over): Text(RunEstimate.overLabel(over)).fontWeight(.semibold).foregroundStyle(StatusTone.running.text)
        case .elapsed(let elapsed): Text("\(Text(RunEstimate.duration(elapsed)).fontWeight(.semibold).foregroundStyle(.primary)) elapsed")
        }
        let jobs = run.jobs
        return HStack(spacing: 0) {
            lead.layoutPriority(2)
            if let step = jobs?.stepName {
                Text(" · \(step)").truncationMode(.tail)
            }
            if let index = jobs?.stepIndex, let count = jobs?.stepCount {
                Text(" · step \(index)/\(count)").layoutPriority(1)
            }
        }
        .font(.system(size: 11))
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    private func plainLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }
}

/// A 4pt track with the estimated progress; diagonal stripes once a run is past its usual time.
private struct ProgressBar: View {
    let fraction: Double
    let striped: Bool

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.primary.opacity(0.08))
                if striped {
                    Canvas { context, size in
                        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(StatusTone.running.fill))
                        var x: CGFloat = -size.height
                        while x < size.width {
                            var stripe = Path()
                            stripe.move(to: CGPoint(x: x, y: size.height))
                            stripe.addLine(to: CGPoint(x: x + size.height, y: 0))
                            stripe.addLine(to: CGPoint(x: x + size.height + 3.5, y: 0))
                            stripe.addLine(to: CGPoint(x: x + 3.5, y: size.height))
                            context.fill(stripe, with: .color(Palette.dynamic(light: 0xE0B64A, dark: 0x9E7A1E)))
                            x += 7
                        }
                    }
                    .clipShape(.capsule)
                } else {
                    Capsule()
                        .fill(StatusTone.running.fill)
                        .frame(width: geometry.size.width * min(max(fraction, 0), 1))
                }
            }
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }
}

/// A still quarter arc over a faint ring: "running" in tiles and for runs that look stuck.
struct RingIcon: View {
    let color: Color

    var body: some View {
        ZStack {
            Circle().stroke(color.opacity(0.28), lineWidth: 2)
            Circle()
                .trim(from: 0, to: 0.25)
                .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .padding(2)
        .frame(width: 16, height: 16)
    }
}
