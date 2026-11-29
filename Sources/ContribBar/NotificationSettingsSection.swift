import SwiftUI

/// Settings › "Notify me when": which Work changes post a notification, whether macOS allows them, and a test.
struct NotificationSettingsSection: View {
    @EnvironmentObject private var work: WorkStore
    @ObservedObject private var notifier = Notifier.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Notify me when").font(.headline)
            GroupBox {
                VStack(alignment: .leading, spacing: 9) {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                        GridRow {
                            toggle("CI fails on my pull request", \.ciFailed)
                            toggle("A deploy needs my approval", \.deployApproval)
                        }
                        GridRow {
                            toggle("My pull request is ready to merge", \.readyToMerge)
                            toggle("Someone requests my review", \.reviewRequested)
                        }
                        GridRow {
                            toggle("Changes are requested", \.changesRequested)
                            toggle("A deploy finishes", \.deployFinished)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Divider()
                    HStack(spacing: 9) {
                        status
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Button("Send test notification") { notifier.sendTest() }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                            .disabled(!notifier.isAvailable)
                    }
                }
                .padding(6)
            }
        }
        .onAppear { notifier.refreshStatus() }
    }

    private func toggle(_ title: String, _ key: WritableKeyPath<NotificationSettings, Bool>) -> some View {
        Toggle(title, isOn: Binding(get: { work.notifications[keyPath: key] }, set: { work.notifications[keyPath: key] = $0 }))
            .toggleStyle(.checkbox)
            .frame(maxWidth: .infinity, alignment: .leading)  // two equal columns, as in the mockup
    }

    /// Nothing while it's allowed or not asked yet.
    @ViewBuilder private var status: some View {
        switch notifier.status {
        case .unavailable:
            // Demo mode is unavailable even in the built app, where this advice would be wrong.
            if !WorkStore.isDemo { Text("Notifications need the built app (build.sh)") }
        case .denied:
            HStack(spacing: 6) {
                Text("Notifications are off for ContribBar in System Settings")
                    .truncationMode(.tail)
                Button("Open Settings") { notifier.openSystemSettings() }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        case .undetermined, .authorized:
            EmptyView()
        }
    }
}
