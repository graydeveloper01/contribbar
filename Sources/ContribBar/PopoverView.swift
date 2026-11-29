import AppKit
import SwiftUI

enum Tab: String, CaseIterable, Identifiable {
    // Raw values are what's saved, so they keep their original (daily) names.
    case today = "Today"
    case week = "7 Days"
    case month = "30 Days"
    case year = "Year"

    var id: Self { self }

    func title(_ granularity: Granularity) -> String {
        switch (self, granularity) {
        case (.today, .weekly): "This Week"
        case (.week, .weekly): "12 Weeks"
        case (.month, .weekly): "26 Weeks"
        default: rawValue
        }
    }
}

enum Appearance {
    static let transparencyKey = "transparency"
    static let defaultTransparency = 0.4
    static let themeKey = "theme"  // must match `UserDefaults.theme` below, which is observed via KVO
    static let cornerRadius: CGFloat = 22
}

enum Theme: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: Self { self }
    var title: String { rawValue.capitalized }

    /// nil means "inherit the system appearance".
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    /// Removes a saved theme this version doesn't know (one an older version offered), so the panel,
    /// the Settings picker and the KVO mirror all agree on `.system`.
    static func dropUnknownSavedValue(in defaults: UserDefaults = .standard) {
        if let saved = defaults.string(forKey: Appearance.themeKey), Theme(rawValue: saved) == nil {
            defaults.removeObject(forKey: Appearance.themeKey)
        }
    }
}

extension UserDefaults {
    /// KVO-observable mirror of `Appearance.themeKey` (the property name must equal the key).
    @objc dynamic var theme: String {
        string(forKey: Appearance.themeKey) ?? Theme.system.rawValue
    }

    /// KVO-observable mirror of `Granularity.key`, so the menu bar follows the panel's toggle.
    @objc dynamic var granularity: String {
        string(forKey: Granularity.key) ?? Granularity.daily.rawValue
    }

    /// KVO-observable mirror of `PanelMode.key`, so the menu bar can follow the panel's mode switch.
    @objc dynamic var panelMode: String {
        string(forKey: PanelMode.key) ?? PanelMode.contributions.rawValue
    }
}

struct PopoverView: View {
    static let width: CGFloat = 640
    static let padding: CGFloat = 18
    static var contentWidth: CGFloat { width - padding * 2 }
    /// Tab picker + tallest tab (the charts, ~230pt), with room to spare so Settings, scrolled to the top,
    /// shows the whole "Notify me when" box (it ends ~299pt down) and ~8pt below it.
    static let bodyHeight: CGFloat = 307

    @EnvironmentObject private var store: ContributionStore
    @EnvironmentObject private var work: WorkStore
    @AppStorage("selectedTab") private var tab: Tab = .today
    @AppStorage(PanelMode.key) private var panelMode: PanelMode = .contributions
    @AppStorage(Appearance.transparencyKey) private var transparency = Appearance.defaultTransparency
    @AppStorage(Granularity.key) private var granularity: Granularity = .daily
    @AppStorage(WorkTab.key) private var workTab: WorkTab = .pullRequests
    @State private var showingSettings = false
    /// Settings' repo picker, which takes over the body and the footer.
    @State private var choosingRepos = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            // Fixed height: the panel never resizes. (Animated window resizes behind Liquid Glass
            // crashed inside the system's glass renderer, and a steady panel feels calmer anyway.)
            Group {
                if showingSettings && choosingRepos {
                    RepoPickerView(back: finishChoosingRepos)
                } else if showingSettings {
                    ScrollView {
                        SettingsView(chooseRepos: { choosingRepos = true }) { showingSettings = false }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                } else if showsWork {
                    WorkView {
                        showingSettings = true
                        choosingRepos = true
                    }
                } else {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 12) {
                            Picker("View", selection: $tab) {
                                ForEach(Tab.allCases) { Text($0.title(granularity)).tag($0) }
                            }
                            .frame(width: 360, alignment: .leading)  // fits the weekly titles; the same in both modes so nothing jumps
                            Spacer(minLength: 0)
                            Picker("Count by", selection: $granularity) {
                                ForEach(Granularity.allCases) { Text($0.title).tag($0) }
                            }
                            .fixedSize()
                            .help("Count contributions by day or by week, here and in the menu bar")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()

                        content
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    }
                }
            }
            .frame(height: Self.bodyHeight, alignment: .top)
            Divider()
            footer
        }
        .padding(Self.padding)
        .frame(width: Self.width)
        // Transparency = how much of the solid backing sits on top of the clear glass.
        .background(
            Color(nsColor: .windowBackgroundColor).opacity(1 - transparency),
            in: .rect(cornerRadius: Appearance.cornerRadius)
        )
        .glassEffect(.clear, in: .rect(cornerRadius: Appearance.cornerRadius))
    }

    /// Work mode, unless Work is hidden in Settings or turned off for another account
    /// (then the store also resets the saved mode).
    private var showsWork: Bool { panelMode == .work && work.showInPanel && !work.availability.isMismatch }

    private func finishChoosingRepos() {
        choosingRepos = false
        work.finishChoosingRepos()
    }

    private var title: String {
        if showsWork, case .ready(let login) = work.availability { return "@\(login)" }
        return store.snapshot.map { "@\($0.login)" } ?? "GitHub Contributions"
    }

    private var subtitle: String? {
        if showsWork {
            if workNeedsSetup { return "Not connected yet" }
            guard work.availability.isReady, work.lastUpdated != nil else { return nil }
            if workTab == .ci, work.ciRuns != nil { return work.ciSummary(repository: nil, now: .now).subtitle }
            if workTab == .deploys, let repos = work.deployRepos, !repos.isEmpty { return work.deploySummary(repository: nil).subtitle }
            return work.summary
        }
        return store.snapshot.map { "\($0.totalContributions.formatted()) contributions in the last year" }
    }

    /// Tooltip for the disabled Work button, naming whatever shows the other account.
    private var workDisabledReason: String? {
        guard case .accountMismatch(let login) = work.availability else { return nil }
        return WorkAvailability.mismatchReason(ghLogin: login, username: store.username, tokenSource: store.tokenSource)
    }

    /// The checklist: gh isn't set up, or didn't answer.
    private var workNeedsSetup: Bool { work.availability.needsSetup || work.ghTimedOutPath != nil }

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                if let subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if work.showInPanel {
                ModeSwitch(
                    mode: Binding(get: { showsWork ? .work : .contributions }, set: { panelMode = $0 }),
                    workDisabledReason: workDisabledReason,
                    showsFailureBadge: work.hasFailures
                )
            }
            let loading = showsWork ? work.isLoading : store.isLoading
            Button {
                if showsWork {
                    workNeedsSetup ? work.checkAgain() : work.pollNow()
                } else {
                    Task { await store.refresh() }
                }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .symbolEffect(.rotate, isActive: loading)
            }
            .help("Refresh")
            .disabled(loading)
            Button {
                if choosingRepos { finishChoosingRepos() }
                showingSettings.toggle()
            } label: {
                Image(systemName: showingSettings ? "xmark" : "gearshape")
            }
            .help(showingSettings ? "Close settings" : "Settings")
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
    }

    @ViewBuilder private var content: some View {
        if let snapshot = store.snapshot {
            switch (tab, granularity) {
            case (.today, .daily): TodayView(snapshot: snapshot)
            case (.today, .weekly): ThisWeekView(snapshot: snapshot)
            case (.week, .daily): RangeView(periods: snapshot.last(7).map(\.period), kind: .days7)
            case (.month, .daily): RangeView(periods: snapshot.last(30).map(\.period), kind: .days30)
            case (.week, .weekly): RangeView(periods: snapshot.lastWeeks(12), kind: .weeks12)
            case (.month, .weekly): RangeView(periods: snapshot.lastWeeks(26), kind: .weeks26)
            case (.year, _): YearView(snapshot: snapshot, granularity: granularity, width: Self.contentWidth)
            }
        } else if store.isLoading {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text(store.errorMessage ?? "No data yet.")
                    .multilineTextAlignment(.center)
                Button("Open Settings") { showingSettings = true }
                    .buttonStyle(.glass)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private var footer: some View {
        if showingSettings && choosingRepos {
            RepoPickerFooter(done: finishChoosingRepos)
        } else if showsWork {
            workFooter
        } else {
            contributionsFooter
        }
    }

    private var workFooter: some View {
        HStack(spacing: 8) {
            Group {
                if work.ghTimedOutPath != nil {
                    Text("GitHub CLI didn't respond, check again.")
                } else if work.availability.needsSetup {
                    Text("Step 1 failing? [Install GitHub CLI](https://cli.github.com)")
                } else if let note = work.rateLimitNote, work.lastUpdated != nil {
                    // Not an error: GitHub asked for a pause, and polling resumes on its own.
                    Label(note, systemImage: "hourglass")
                        .help("GitHub asked ContribBar to slow down. What's shown is from the last refresh.")
                } else if let error = work.errorMessage, work.lastUpdated != nil {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .help(error)
                } else if work.isLoading && work.lastUpdated == nil {
                    Text("Refreshing…")
                } else if let updated = work.lastUpdated {
                    let time = updated.formatted(date: .omitted, time: .shortened)
                    if let warning = work.partialWarning {
                        // Not an error: everything else is current, and the missing parts show their last known state.
                        Label("Updated \(time) · some items couldn't load", systemImage: "exclamationmark.circle")
                            .help(warning)
                    } else if workTab == .deploys, let repos = work.deployRepos {
                        Text(repos.count == 1 ? "Updated \(time) · 1 watched repo" : "Updated \(time) · \(repos.count) watched repos")
                    } else {
                        Text(work.runningDescription.map { "Updated \(time) · every 20 s while \($0)" } ?? "Updated \(time)")
                    }
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(1)

            Spacer()

            if !workNeedsSetup {
                Button {
                    NSWorkspace.shared.open(URL(string: "https://github.com/pulls")!)
                } label: {
                    Label("Open on GitHub", systemImage: "arrow.up.right")
                }
            }
            quitButton
        }
        .buttonStyle(.glass)
    }

    private var quitButton: some View {
        Button {
            NSApp.terminate(nil)
        } label: {
            Label("Quit", systemImage: "power")
        }
        .keyboardShortcut("q")
    }

    private var contributionsFooter: some View {
        HStack(spacing: 8) {
            Group {
                if let error = store.errorMessage, store.snapshot != nil {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .help(error)
                } else if store.isLoading {
                    Text("Refreshing…")
                } else if let snapshot = store.snapshot {
                    let time = snapshot.fetchedAt.formatted(date: .omitted, time: .shortened)
                    if case .publicFallback = store.dataSource {
                        Text("Updated \(time) · public graph")
                            .help("GitHub's API isn't responding, so this is the public profile graph. The API is retried on the next refresh.")
                    } else {
                        Text("Updated \(time)")
                    }
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(1)

            Spacer()

            if let login = store.snapshot?.login,
               let url = URL(string: "https://github.com/\(login)") {
                Button {
                    WebLink.open(url)
                } label: {
                    Label("GitHub Profile", systemImage: "arrow.up.right")
                }
            }
            quitButton
        }
        .buttonStyle(.glass)
    }
}

struct StatTile<Icon: View>: View {
    let title: String
    let value: String
    @ViewBuilder let icon: Icon

    var body: some View {
        HStack(spacing: 10) {
            icon
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.headline)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
    }
}

extension StatTile where Icon == AccentSymbol {
    init(title: String, value: String, symbol: String) {
        self.init(title: title, value: value) { AccentSymbol(name: symbol) }
    }
}

/// An SF Symbol in the contribution accent colour (the original tiles' icon).
struct AccentSymbol: View {
    let name: String
    @Environment(\.palette) private var palette

    var body: some View {
        Image(systemName: name).foregroundStyle(palette.accent)
    }
}

extension Int {
    var contributionsLabel: String { self == 1 ? "1 contribution" : "\(formatted()) contributions" }
}
