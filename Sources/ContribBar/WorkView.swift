import AppKit
import SwiftUI

/// The panel body in Work mode: setup checklist until gh is ready, then the Pull Requests / CI / Deploys tabs.
struct WorkView: View {
    @EnvironmentObject private var work: WorkStore
    @AppStorage(WorkTab.key) private var tab: WorkTab = .pullRequests

    var body: some View {
        if work.availability.needsSetup || work.ghTimedOutPath != nil {
            WorkLockedView()
        } else {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Picker("View", selection: $tab) {
                        ForEach(WorkTab.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Spacer(minLength: 0)
                    switch tab {
                    case .pullRequests: PRFilterMenu()
                    case .ci: CIRepoMenu()
                    case .deploys: EmptyView()
                    }
                }

                Group {
                    switch tab {
                    case .pullRequests: PullRequestsView()
                    case .ci: CIView()
                    case .deploys: ComingSoonView(symbol: "shippingbox", title: "Deploys are coming soon")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
    }
}

private struct ComingSoonView: View {
    let symbol: String
    let title: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(title)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The header's two-icon capsule: contributions / pull requests. Work can be turned off (account mismatch),
/// in which case its button stays hoverable so the tooltip can explain why.
struct ModeSwitch: View {
    @Binding var mode: PanelMode
    /// Non-nil disables the Work button, with this as its tooltip.
    let workDisabledReason: String?
    /// Red dot on the Work icon: one of your PRs has failing checks.
    let showsFailureBadge: Bool

    var body: some View {
        HStack(spacing: 2) {
            segment(.contributions, symbol: "square.grid.2x2.fill", label: "Contributions")
            segment(.work, symbol: "arrow.triangle.pull", label: "Pull requests and CI")
        }
        .padding(2)
        .glassEffect(.regular, in: .capsule)
    }

    private func segment(_ value: PanelMode, symbol: String, label: String) -> some View {
        let disabled = value == .work && workDisabledReason != nil
        let selected = mode == value && !disabled
        return Button {
            if !disabled { mode = value }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(disabled ? AnyShapeStyle(.tertiary) : selected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .frame(width: 30, height: 24)
                .background {
                    if selected {
                        Capsule().fill(.primary.opacity(0.15))
                    } else if disabled {
                        Capsule().strokeBorder(.primary.opacity(0.25), lineWidth: 1)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if value == .work && showsFailureBadge && !disabled {
                        Circle()
                            .fill(StatusTone.failure.fill)
                            .frame(width: 7, height: 7)
                            .padding(1.5)
                            .background(Color(nsColor: .windowBackgroundColor), in: .circle)  // separates it from the glyph
                            .offset(x: 1, y: -1)
                    }
                }
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .help(disabled ? (workDisabledReason ?? "") : label)
        .accessibilityLabel(disabled ? "\(label) (unavailable)" : label)
        .accessibilityValue(selected ? "Selected" : "")
        .accessibilityHint(disabled ? (workDisabledReason ?? "") : "")
    }
}

/// failed › running › passed › none, as an icon.
struct CIStatusIcon: View {
    let status: CIStatus
    /// Running, but nothing is executing yet (queued, waiting, stuck): a still ring instead of a spinner.
    var queued = false
    var size: CGFloat = 16

    var body: some View {
        Group {
            switch status {
            case .failed:
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.white, StatusTone.failure.fill)
                    .accessibilityLabel("Checks failed")
            case .running where queued:
                PendingRing(color: StatusTone.running.fill)
                    .padding(size / 8)
                    .accessibilityLabel("Checks queued")
            case .running:
                RunningRing(color: StatusTone.running.fill)
                    .padding(size / 8)
                    .accessibilityLabel("Checks running")
            case .passed:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.white, StatusTone.success.fill)
                    .accessibilityLabel("Checks passed")
            case .none:
                Image(systemName: "circle.dashed")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("No checks")
            }
        }
        .font(.system(size: size))
        .frame(width: size, height: size)
    }
}

/// The spinner at rest, its arc faint: like the menu bar's queued dot.
struct PendingRing: View {
    let color: Color

    var body: some View {
        ZStack {
            Circle().stroke(color.opacity(0.28), lineWidth: 2)
            Circle()
                .trim(from: 0, to: 0.25)
                .stroke(color.opacity(0.6), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
    }
}

/// A spinning quarter arc over a faint ring, like the mockups' running indicator.
struct RunningRing: View {
    let color: Color

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in  // 30 fps is plenty for a 16pt spinner
            let angle = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.1) / 1.1 * 360
            ZStack {
                Circle().stroke(color.opacity(0.28), lineWidth: 2)
                Circle()
                    .trim(from: 0, to: 0.25)
                    .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(angle - 90))
            }
        }
    }
}
