import AppKit
import os
import UserNotifications

/// Posts the Work section's notifications and tracks whether macOS allows them.
/// Only works from the built `.app`: `UNUserNotificationCenter.current()` throws an uncatchable exception in
/// a bare executable (`swift run`), so every use goes through `isAvailable`.
@MainActor
final class Notifier: NSObject, ObservableObject {
    static let shared = Notifier()

    enum Status: Equatable {
        /// Not the built app, or demo mode.
        case unavailable
        /// Not asked yet, or not known yet.
        case undetermined
        case authorized
        /// Turned off in System Settings. Also what macOS reports while its permission prompt is still up.
        case denied
    }

    @Published private(set) var status: Status

    /// A bundled app with an identifier: the only place the notification center can be used.
    nonisolated static var isBundledApp: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    var isAvailable: Bool { Self.isBundledApp && !WorkStore.isDemo }

    nonisolated private static let log = Logger(subsystem: "local.contribbar", category: "notifications")
    private var askedThisLaunch = false
    private var activeObserver: NSObjectProtocol?

    private override init() {
        status = Self.isBundledApp && !WorkStore.isDemo ? .undetermined : .unavailable
        super.init()
    }

    /// From `applicationWillFinishLaunching`, so a click that launched the app still reaches the delegate.
    func activate() {
        guard isAvailable else { return }
        UNUserNotificationCenter.current().delegate = self
        refreshStatus()
        // Coming back from System Settings (or opening the panel) picks up a changed permission.
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshStatus() }
        }
    }

    func refreshStatus() {
        guard isAvailable else { return }
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            status = switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral: .authorized
            case .denied: .denied
            case .notDetermined: .undetermined
            @unknown default: .undetermined
            }
        }
    }

    /// Asks once per launch, and only if macOS hasn't been asked before. (While its prompt is up the status
    /// reads "denied", so it's never asked twice.)
    func requestAuthorizationIfNeeded() {
        guard isAvailable, !askedThisLaunch else { return }
        askedThisLaunch = true
        Task { await requestIfUndetermined() }
    }

    private func requestIfUndetermined() async {
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .notDetermined else { return refreshStatus() }
        do {
            _ = try await center.requestAuthorization(options: [.alert, .sound])
        } catch {
            Self.log.error("Notification permission request failed: \(error.localizedDescription, privacy: .public)")
        }
        refreshStatus()
    }

    func post(_ events: [NotificationEvents.Event]) {
        guard isAvailable else { return }
        for event in events {
            add(id: event.id, title: event.title, body: event.body, url: event.url)
        }
    }

    /// Settings › "Send test notification". Asks for permission first if it never was.
    func sendTest() {
        guard isAvailable else { return }
        Task {
            await requestIfUndetermined()
            add(id: "test", title: "ContribBar notification test", body: "Notifications are working.", url: nil)
        }
    }

    /// System Settings › Notifications, at ContribBar's entry where macOS supports it.
    func openSystemSettings() {
        let id = Bundle.main.bundleIdentifier.map { "?id=\($0)" } ?? ""
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension\(id)") {
            NSWorkspace.shared.open(url)
        }
    }

    /// The same identifier replaces an earlier banner instead of stacking. A denied permission makes `add`
    /// succeed without showing anything, so success isn't taken as delivered.
    private func add(id: String, title: String, body: String, url: URL?) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let url { content.userInfo = ["url": url.absoluteString] }
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error { Self.log.error("Notification not added: \(error.localizedDescription, privacy: .public)") }
        }
    }
}

extension Notifier: UNUserNotificationCenterDelegate {
    /// ContribBar is often frontmost (its panel is open): show the banner anyway.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    /// A click opens what it's about on github.com.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let link = response.actionIdentifier == UNNotificationDefaultActionIdentifier
            ? (response.notification.request.content.userInfo["url"] as? String).flatMap(URL.init(string:))
            : nil
        if let link {
            DispatchQueue.main.async { NSWorkspace.shared.open(link) }
        }
        completionHandler()
    }
}
