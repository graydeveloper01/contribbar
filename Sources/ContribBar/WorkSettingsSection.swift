import SwiftUI

/// Settings › "Pull requests, CI & deploys": whether Work shows in the panel, the GitHub CLI account,
/// and which repos CI and deploys watch. Notification choices follow in `NotificationSettingsSection`.
struct WorkSettingsSection: View {
    @EnvironmentObject private var work: WorkStore
    let chooseRepos: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Pull requests, CI & deploys").font(.headline)
                Spacer()
                Toggle("Show in panel", isOn: $work.showInPanel)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Show the Contributions / Work switch in the panel")
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 9) {
                    cliStatus
                    Divider()
                    HStack(spacing: 9) {
                        Text("Repos for CI & deploys")
                            .frame(width: 150, alignment: .leading)
                        Text(reposText)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .help(reposText)
                        Button("Choose…", action: chooseRepos)
                            .buttonStyle(.glass)
                            .controlSize(.small)
                            .disabled(!work.availability.isReady)
                    }
                    Text("Pull requests and reviews come from all your repos. CI on your default branches and deploys come from the repos you choose.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(6)
            }
        }
    }

    private var reposText: String {
        if work.chosenRepos.isEmpty {
            return work.availability.isReady ? (work.isLoadingRepos ? "Loading…" : "None") : "Connect the GitHub CLI first"
        }
        let list = ChosenRepos.list(work.chosenRepos)
        return work.chosenAreCustom ? list : "Suggested: \(list)"
    }

    private var cliStatus: some View {
        HStack(spacing: 9) {
            Group {
                if work.availability.isReady {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.white, StatusTone.success.fill)
                } else if work.availability == .checking {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.white, StatusTone.failure.fill)
                }
            }
            .font(.system(size: 16))
            .frame(width: 16, height: 16)
            cliText
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            if !work.availability.isReady && work.availability != .checking {
                Button("Check again") { work.checkAgain() }
                    .buttonStyle(.glass)
                    .controlSize(.small)
            }
        }
    }

    private var cliText: Text {
        switch work.availability {
        case .ready(let login):
            Text("GitHub CLI · signed in as \(Text("@\(login)").fontWeight(.semibold)) \(Text("· private repos included").foregroundStyle(.secondary))")
        case .checking:
            Text("GitHub CLI · checking…")
        case .ghNotInstalled:
            Text("GitHub CLI isn't installed \(Text("· brew install gh").foregroundStyle(.secondary))")
        case .ghSignedOut:
            Text("GitHub CLI is signed out \(Text("· run gh auth login").foregroundStyle(.secondary))")
        case .missingRepoScope(_, let login):
            Text("GitHub CLI · @\(login) can't read private repos \(Text("· gh auth refresh -s repo").foregroundStyle(.secondary))")
        case .accountMismatch(let login):
            Text("GitHub CLI is signed in as @\(login) \(Text("· a different account from Contributions").foregroundStyle(.secondary))")
        }
    }
}
