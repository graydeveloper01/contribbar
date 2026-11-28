import AppKit
import SwiftUI

@main
struct ContribBarApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    var body: some Scene {
        // Everything lives in the status item's panel; SwiftUI just needs a scene.
        Settings { EmptyView() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var store: ContributionStore?
    private var work: WorkStore?
    private var statusController: StatusController?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Before launch finishes, so a notification click that launched the app reaches its delegate.
        Notifier.shared.activate()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu bar only — no Dock icon (also covers `swift run`, which has no Info.plist).
        NSApp.setActivationPolicy(.accessory)
        Theme.dropUnknownSavedValue()  // before any view or KVO observer reads it
        let store = ContributionStore()
        self.store = store
        let work = WorkStore(contributions: store)
        self.work = work
        statusController = StatusController(store: store, work: work)
    }
}
