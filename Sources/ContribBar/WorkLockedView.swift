import AppKit
import SwiftUI

/// Work isn't available yet: walks through installing gh, signing in, and granting private repo access.
struct WorkLockedView: View {
    @EnvironmentObject private var work: WorkStore

    private enum StepState { case done, current, pending }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.triangle.pull")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 38, height: 38)
                    .background(Color.accentColor.opacity(0.12), in: .circle)
                VStack(alignment: .leading, spacing: 2) {
                    Text("See your pull requests, CI and deploys")
                        .font(.system(size: 15, weight: .bold))
                    Text("ContribBar uses your GitHub CLI login, so there's no token to paste.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            VStack(spacing: 0) {
                step(1, "GitHub CLI installed", installState) {
                    if let path = work.availability.ghPath ?? work.ghTimedOutPath {
                        Text(path).font(.system(size: 12).monospaced())
                    } else {
                        CommandHint(command: "brew install gh")
                    }
                }
                Divider().padding(.horizontal, 10)
                step(2, "Sign in", signInState) {
                    if work.ghTimedOutPath != nil {
                        // gh hung (often a Keychain prompt after an upgrade): not signed out, so no "gh auth login".
                        Text("didn't respond, check again")
                    } else {
                        switch signInState {
                        case .done:
                            if case .missingRepoScope(_, let login) = work.availability { Text("@\(login)") }
                        case .current: CommandHint(command: "gh auth login")
                        case .pending: Text("after installing")
                        }
                    }
                }
                Divider().padding(.horizontal, 10)
                step(3, "Access to private repos", repoState) {
                    switch repoState {
                    case .current: CommandHint(command: "gh auth refresh -s repo")
                    case .done, .pending: Text("checked after you sign in")
                    }
                }
            }
            .padding(.vertical, 4)
            .background(.primary.opacity(0.04), in: .rect(cornerRadius: 12))

            HStack(spacing: 12) {
                Button {
                    work.checkAgain()
                } label: {
                    Text("Check again")
                        .fontWeight(.semibold)
                        .opacity(work.isLoading ? 0 : 1)
                        .overlay { if work.isLoading { ProgressView().controlSize(.small) } }
                }
                .buttonStyle(.glassProminent)
                .disabled(work.isLoading)
                Text("Also checked every time the panel opens.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var installState: StepState {
        work.availability == .ghNotInstalled ? .current : .done
    }

    private var signInState: StepState {
        if work.ghTimedOutPath != nil { return .current }
        return switch work.availability {
        case .ghNotInstalled: .pending
        case .ghSignedOut: .current
        default: .done
        }
    }

    private var repoState: StepState {
        if case .missingRepoScope = work.availability { .current } else { .pending }
    }

    private func step(_ number: Int, _ title: String, _ state: StepState, @ViewBuilder detail: () -> some View) -> some View {
        HStack(spacing: 10) {
            Group {
                switch state {
                case .done:
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(.white, StatusTone.success.fill)
                case .current, .pending:
                    Text("\(number)")
                        .font(.system(size: 10, weight: .bold))
                        .frame(width: 18, height: 18)
                        .overlay(Circle().strokeBorder(lineWidth: 1.6))
                        .foregroundStyle(state == .current ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
                }
            }
            .frame(width: 18, height: 18)
            Text(title)
                .fontWeight(state == .current ? .semibold : .regular)
                .foregroundStyle(state == .pending ? .secondary : .primary)
            Spacer(minLength: 8)
            detail()
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .font(.system(size: 13))
        .padding(.horizontal, 10)
        .frame(height: 34)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Step \(number): \(title)\(state == .done ? ", done" : "")")
    }
}

/// A command to run in Terminal, with a Copy button.
private struct CommandHint: View {
    let command: String
    @State private var copied = false

    var body: some View {
        HStack(spacing: 6) {
            Text(command)
                .font(.system(size: 12).monospaced())
                .foregroundStyle(.primary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(.primary.opacity(0.06), in: .rect(cornerRadius: 5))
                .textSelection(.enabled)
            Button(copied ? "Copied" : "Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    copied = false
                }
            }
            .font(.system(size: 11))
            .buttonStyle(.glass)
            .controlSize(.small)
            .help("Copy “\(command)” to paste into Terminal")
        }
    }
}
