import SwiftUI

/// Settings sub-view: choose the repos whose default-branch CI and deploys are watched.
/// Each checkbox saves right away; Done (in the footer) and "Settings" just go back.
struct RepoPickerView: View {
    @EnvironmentObject private var work: WorkStore
    let back: () -> Void
    @State private var search = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button(action: back) {
                    HStack(spacing: 2) {
                        Image(systemName: "chevron.left").fontWeight(.semibold)
                        Text("Settings")
                    }
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.tint)
                .help("Back to Settings")
                Text("Repos for CI & deploys").font(.headline)
                Spacer()
                if let list = work.repoList {
                    Text("\(work.chosenRepos.count) of \(list.totalCount) chosen")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search your repos", text: $search)
                    .textFieldStyle(.plain)
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(.primary.opacity(0.06), in: .rect(cornerRadius: 8))

            list
        }
        .onAppear { work.loadReposIfNeeded() }
    }

    @ViewBuilder private var list: some View {
        if let repoList = work.repoList {
            let query = search.trimmingCharacters(in: .whitespaces)
            let matches = { (name: String) in query.isEmpty || name.localizedCaseInsensitiveContains(query) }
            let byName = Dictionary(repoList.repos.map { ($0.nameWithOwner.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
            let chosen = work.chosenRepos
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                .filter(matches)
            let others = repoList.repos.filter { !work.isChosen($0.nameWithOwner) && matches($0.nameWithOwner) }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !chosen.isEmpty {
                        header("Chosen")
                        ForEach(chosen, id: \.self) { name in
                            RepoRow(name: name, repo: byName[name.lowercased()], chosen: true,
                                    notFound: work.unavailableRepos.contains(name.lowercased())) { work.setChosen(name, $0) }
                        }
                    }
                    if !others.isEmpty {
                        header("All repos · most recently pushed")
                            .padding(.top, chosen.isEmpty ? 0 : 4)
                        ForEach(others) { repo in
                            RepoRow(name: repo.nameWithOwner, repo: repo, chosen: false) { work.setChosen(repo.nameWithOwner, $0) }
                        }
                    }
                    if chosen.isEmpty && others.isEmpty {
                        Text(query.isEmpty ? "No repos" : "No repos match “\(query)”")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 30)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        } else if let error = work.repoError {
            MessageView(symbol: "exclamationmark.triangle", message: error) {
                Button("Try again") { work.loadReposIfNeeded(maxAge: 0) }
                    .buttonStyle(.glass)
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func header(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.44)
            .foregroundStyle(.secondary)
            .frame(height: 20)
            .padding(.horizontal, 8)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Footer while choosing repos: where the suggestion comes from (or that many chosen repos take turns), and Done.
struct RepoPickerFooter: View {
    @EnvironmentObject private var work: WorkStore
    let done: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if work.chosenRepos.count > ChosenRepos.perPoll {
                    Label("Checked in rotation; updates may lag", systemImage: "arrow.triangle.2.circlepath")
                        .help("CI is checked in up to \(ChosenRepos.perPoll) chosen repos per refresh, taking turns, to stay well within GitHub's rate limit.")
                } else {
                    Text("Suggested: repos pushed to in the last 30 days")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            Spacer()
            Button("Done", action: done)
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
        }
    }
}

private struct RepoRow: View {
    let name: String
    /// nil for a chosen repo that's no longer in your list (renamed, archived, access removed).
    let repo: RepoInfo?
    let chosen: Bool
    /// Its runs came back 404: renamed, deleted, or no longer visible to you.
    var notFound = false
    let set: (Bool) -> Void
    @State private var hovering = false

    var body: some View {
        let owner = name.split(separator: "/").first.map { "\($0)/" } ?? ""
        let short = name.split(separator: "/").dropFirst().joined(separator: "/")
        let noWorkflows = repo.map { !$0.hasWorkflows } ?? false
        Toggle(isOn: Binding(get: { chosen }, set: set)) {
            HStack(spacing: 10) {
                Text("\(Text(owner).foregroundStyle(.secondary))\(short)")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if notFound {
                    Tag(text: "Not found", plain: true)
                        .help("GitHub can't find this repo's runs: it may have been renamed or deleted, or you lost access.")
                }
                if let repo {
                    if repo.hasWorkflows { Tag(text: "Actions") }
                    if repo.hasDeployments { Tag(text: "Deploys") }
                    if !repo.hasWorkflows && !repo.hasDeployments { Tag(text: "No workflows", plain: true) }
                }
                // Sized by the widest age the app can show, so every age fits on one line and the tags line up.
                Text(verbatim: "pushed \(CompactAge.widest)")
                    .hidden()
                    .overlay(alignment: .trailing) {
                        Text(repo?.pushedAt.map { "pushed \(CompactAge.string(from: $0))" } ?? "")
                            .foregroundStyle(.secondary)
                    }
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .toggleStyle(.checkbox)
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(.primary.opacity(hovering ? 0.06 : 0), in: .rect(cornerRadius: 7))
        .opacity(noWorkflows && !chosen ? 0.5 : 1)
        .onHover { hovering = $0 }
    }
}

private struct Tag: View {
    let text: String
    var plain = false

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(.primary.opacity(plain ? 0 : 0.08), in: .rect(cornerRadius: 4))
            .fixedSize()
    }
}
