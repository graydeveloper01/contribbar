import AppKit
import SwiftUI

/// The Pull Requests tab: your PRs (worst first), then those waiting on your review (oldest request first),
/// plus "Involving you" when that filter is on.
struct PullRequestsView: View {
    @EnvironmentObject private var work: WorkStore

    var body: some View {
        let sections = work.sections
        if work.lastUpdated == nil {
            if let error = work.errorMessage, !work.isLoading {
                MessageView(symbol: "exclamationmark.triangle", message: error) {
                    Button("Try again") { work.pollNow() }
                        .buttonStyle(.glass)
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if sections.isEmpty {
            MessageView(
                symbol: "checkmark.circle",
                message: "No open pull requests",
                detail: work.filters.isDefault ? nil : "Some are hidden by the filter."
            ) {
                if !work.filters.isDefault {
                    Button("Reset filter") { work.resetFilters() }
                        .buttonStyle(.glass)
                }
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if !sections.yours.isEmpty {
                        SectionHeader(title: "Yours", count: sections.yours.count)
                        ForEach(sections.yours) { YourPRRow(pr: $0) }
                    }
                    if !sections.reviews.isEmpty {
                        SectionHeader(title: "Waiting on your review", count: sections.reviews.count)
                            .padding(.top, sections.yours.isEmpty ? 0 : 6)
                        ForEach(sections.reviews) { OtherPRRow(pr: $0, kind: .review) }
                    }
                    if let involving = sections.involving, !involving.isEmpty {
                        SectionHeader(title: "Involving you", count: involving.count)
                            .padding(.top, 6)
                        ForEach(involving) { OtherPRRow(pr: $0, kind: .involving) }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.automatic)
        }
    }
}

// MARK: - Filter menu

struct PRFilterMenu: View {
    @EnvironmentObject private var work: WorkStore

    var body: some View {
        let teamCount = work.sections.teamOnlyCount
        Menu {
            Section("Your pull requests") {
                Toggle("Authored by me", isOn: $work.filters.authored)
                Toggle("Assigned to me", isOn: $work.filters.assigned)
                Toggle("Include drafts", isOn: $work.filters.includeDrafts)
                    .badge(Text("dimmed"))
            }
            Section("Review requests") {
                Toggle("Requested from me", isOn: $work.filters.requestedFromMe)
                Toggle("Requested from my teams", isOn: $work.filters.requestedFromTeams)
                    .badge(teamCount > 0 ? Text("+\(teamCount)") : nil)
            }
            Section {
                Toggle("Mentions and threads I'm in", isOn: $work.filters.involves)
                Toggle("Only my chosen repos", isOn: $work.filters.onlyChosenRepos)
            }
            Section {
                Button("Reset to defaults") { work.resetFilters() }
                    .disabled(work.filters.isDefault)
            }
        } label: {
            Label("Filter", systemImage: "line.3.horizontal.decrease")
        }
        .menuIndicator(.visible)
        .fixedSize()
        .help("Choose which pull requests to show")
    }
}

// MARK: - Rows

private struct SectionHeader: View {
    let title: String
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            Text(title.uppercased())
                .foregroundStyle(.secondary)
            Text("\(count)")
                .foregroundStyle(.tertiary)
        }
        .font(.system(size: 11, weight: .semibold))
        .tracking(0.44)
        .frame(height: 18)
        .padding(.horizontal, 8)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// One of your PRs: CI status icon, title, checks summary, review chip, and Log on failures.
private struct YourPRRow: View {
    let pr: PullRequest
    @EnvironmentObject private var work: WorkStore

    var body: some View {
        PRRow(pr: pr) {
            CIStatusIcon(status: pr.ci, queued: pr.isQueued(now: .now))
        } meta: {
            // Ticks while a run is live, for its "~1 min left".
            TimelineView(.periodic(from: .now, by: pr.ci == .running ? 1 : 3600)) { context in
                Text("\(pr.repository) #\(String(pr.number)) · \(checksSummary(now: context.date))\(pr.isDraft ? "" : " · updated \(RelativeAge.string(from: pr.updatedAt))")")
            }
        } trailing: {
            if let chip = pr.chip { Chip(chip: chip) }
            if let log = pr.failingLogURL {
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
                .help("Open the failing check")
            }
        }
    }

    private func checksSummary(now: Date) -> Text {
        switch pr.ci {
        case .failed:
            let failed = pr.failedChecks.count
            let text = failed > 0 && pr.checkCount > 0 ? "\(failed) of \(pr.checkCount) checks failed" : "checks failed"
            return Text(text).foregroundStyle(StatusTone.failure.text)
        case .running:
            // Only checks executing now; queued, waiting-for-approval or stuck ones read as queued.
            let live = pr.liveChecks(now: now)
            guard !live.isEmpty else { return Text("checks queued") }
            var text = live.count == 1 ? "\(live[0].name) running" : "\(live.count) checks running"
            if let run = work.liveRun(for: pr, now: now) {
                switch RunEstimate.progress(elapsed: now.timeIntervalSince(run.startedAt), typical: run.typical) {
                case .remaining(let left, _): text += ", " + RunEstimate.remainingLabel(left)
                case .over(let over): text += ", " + RunEstimate.overLabel(over)
                case .elapsed: break
                }
            }
            return Text(text).foregroundStyle(StatusTone.running.text)
        case .passed:
            return Text(pr.checkCount == 1 ? "1 check passed" : "all \(pr.checkCount) checks passed")
        case .none:
            return Text(pr.isDraft ? "draft · no checks yet" : "no checks")
        }
    }
}

/// Someone else's PR: author avatar, title, who and when, and the diff size.
private struct OtherPRRow: View {
    enum Kind { case review, involving }

    let pr: PullRequest
    let kind: Kind

    var body: some View {
        PRRow(pr: pr) {
            Avatar(login: pr.author)
        } meta: {
            Text("\(pr.repository) #\(String(pr.number)) · @\(pr.author ?? "ghost") · \(when)\(checks)")
        } trailing: {
            HStack(spacing: 4) {
                Text("+\(pr.additions)").foregroundStyle(StatusTone.success.text)
                Text("−\(pr.deletions)").foregroundStyle(StatusTone.failure.text)
            }
            .font(.system(size: 11).monospaced())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(pr.additions) additions, \(pr.deletions) deletions")
        }
    }

    private var when: Text {
        switch kind {
        case .review:
            let requested = pr.reviewRequestedAt ?? pr.createdAt
            let text = Text("requested \(RelativeAge.string(from: requested))")
            // Waiting a day or more is worth a nudge.
            return Date.now.timeIntervalSince(requested) >= 86_400 ? text.foregroundStyle(StatusTone.running.text) : text
        case .involving:
            return Text("updated \(RelativeAge.string(from: pr.updatedAt))")
        }
    }

    private var checks: Text {
        switch pr.ci {
        case .passed: Text(" · \(Text("checks passed").foregroundStyle(StatusTone.success.text))")
        case .failed: Text(" · \(Text("checks failed").foregroundStyle(StatusTone.failure.text))")
        case .running, .none: Text("")
        }
    }
}

/// Shared row layout: clicking anywhere but a trailing button opens the PR. Drafts are dimmed.
private struct PRRow<Leading: View, Meta: View, Trailing: View>: View {
    let pr: PullRequest
    @ViewBuilder let leading: Leading
    @ViewBuilder let meta: Meta
    @ViewBuilder let trailing: Trailing
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Button {
                NSWorkspace.shared.open(pr.url)
            } label: {
                HStack(spacing: 10) {
                    leading
                    VStack(alignment: .leading, spacing: 1) {
                        Text(pr.title)
                            .font(.system(size: 13, weight: .medium))
                        meta
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(pr.title)
            trailing
        }
        .padding(.horizontal, 8)
        .frame(height: 38)
        .background(.primary.opacity(hovering ? 0.07 : 0), in: .rect(cornerRadius: 8))
        .opacity(pr.isDraft ? 0.55 : 1)
        .onHover { hovering = $0 }
    }
}

private struct Chip: View {
    let chip: ReviewChip

    var body: some View {
        let color: AnyShapeStyle = switch chip.tone {
        case .failure: AnyShapeStyle(StatusTone.failure.text)
        case .success: AnyShapeStyle(StatusTone.success.text)
        case .neutral: AnyShapeStyle(.secondary)
        }
        Text(chip.title)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(color.opacity(chip.tone == .neutral ? 0.12 : 0.16), in: .capsule)
            .fixedSize()
    }
}

/// Initials on a colour picked from the login, so each person keeps theirs.
private struct Avatar: View {
    let login: String?

    private static let colors: [UInt32] = [0x8957E5, 0x1F6FEB, 0xBF3989, 0x1A7F37, 0xBC4C00, 0x0E7490]

    var body: some View {
        let name = login ?? "?"
        let hash = name.lowercased().unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        Text(name.prefix(2).uppercased())
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 18, height: 18)
            .background(Palette.dynamic(light: Self.colors[hash % Self.colors.count], dark: Self.colors[hash % Self.colors.count]),
                        in: .circle)
            .accessibilityHidden(true)
    }
}

/// Centered icon + message + optional action, for empty and error states.
struct MessageView<Action: View>: View {
    let symbol: String
    let message: String
    var detail: String?
    @ViewBuilder var action: Action

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            VStack(spacing: 2) {
                Text(message)
                if let detail {
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center)
            action
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
