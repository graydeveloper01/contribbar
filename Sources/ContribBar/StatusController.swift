import AppKit
import Combine
import SwiftUI

/// Owns the menu bar item and a borderless glass panel that drops down beneath it.
/// (Used instead of MenuBarExtra so we control the window background and its transparency.)
@MainActor
final class StatusController: NSObject {
    private let store: ContributionStore
    private let work: WorkStore
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let panel: GlassPanel
    private var buttonSubscriptions: Set<AnyCancellable> = []
    private var themeSubscription: AnyCancellable?
    /// Spinner frames and the countdown; runs only while something is running.
    private var animationTimer: Timer?
    private var animationInterval: TimeInterval = 0
    /// Redraws when the next "just finished" halo should go out.
    private var haloTimer: Timer?
    private var haloDate: Date?
    /// Work state is recomputed at most once a second; spinner frames in between reuse it.
    private var cachedWorkState: (second: Int, state: WorkMenuBarState?, glyph: ContributionsGlyph?)?
    private var observers: [NSObjectProtocol] = []
    private var clickMonitor: Any?
    private var lastHidden = Date.distantPast

    init(store: ContributionStore, work: WorkStore) {
        self.store = store
        self.work = work
        panel = GlassPanel(content: PopoverView().environmentObject(store).environmentObject(work))
        super.init()

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePanel)
            button.imagePosition = .imageLeading
        }
        // Anything the item shows: contributions, the panel's mode and granularity, and Work's data.
        // (objectWillChange fires before the change, so the update runs on the next turn of the run loop.)
        let defaults = UserDefaults.standard
        Publishers.Merge4(
            store.$snapshot.map { _ in () },
            defaults.publisher(for: \.granularity).removeDuplicates().map { _ in () },
            defaults.publisher(for: \.panelMode).removeDuplicates().map { _ in () },
            work.objectWillChange.map { _ in () }
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] in
            self?.cachedWorkState = nil
            self?.updateButton()
        }
        .store(in: &buttonSubscriptions)
        // Applying the theme to the window (not just SwiftUI) also switches the glass and the AppKit-backed colors.
        themeSubscription = UserDefaults.standard.publisher(for: \.theme).sink { [weak self] value in
            self?.panel.appearance = (Theme(rawValue: value) ?? .system).nsAppearance
        }

        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.hidePanel() }
        })
    }

    /// The menu bar follows the panel's mode, unless Work is hidden or turned off for another account.
    private var showsWork: Bool {
        UserDefaults.standard.panelMode == PanelMode.work.rawValue && work.showInPanel && !work.availability.isMismatch
    }

    private func updateButton() {
        guard let button = statusItem.button else { return }
        let now = Date.now
        let second = Int(now.timeIntervalSinceReferenceDate)
        if cachedWorkState?.second != second {
            let ready = work.availability.isReady && work.lastUpdated != nil
            cachedWorkState = (second, ready ? work.menuBarState(now: now) : nil, work.contributionsGlyph(now: now))
        }
        let spin = now.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: WorkMenuBarIcon.spinPeriod) / WorkMenuBarIcon.spinPeriod
        let animating: Bool
        let spinning: Bool

        if showsWork {
            let state = cachedWorkState?.state
            let summary = state?.summary ?? (work.availability.needsSetup
                ? "Pull requests: the GitHub CLI isn't connected yet."
                : work.ghTimedOutPath != nil ? "Pull requests: the GitHub CLI didn't respond." : "Pull requests: loading…")
            let image = WorkMenuBarIcon.image(for: state, spin: spin)
            image.accessibilityDescription = summary
            button.image = image
            button.title = ""
            // Only when it changes: resetting a tooltip while it's showing would hide it.
            if button.toolTip != summary {
                button.toolTip = summary
                button.setAccessibilityLabel(summary)
            }
            animating = state?.isAnimating ?? false
            spinning = state?.hasSpinner ?? false
        } else {
            let glyph = cachedWorkState?.glyph
            updateContributions(button, glyph: glyph, spin: spin)
            animating = glyph == .running
            spinning = animating
        }

        scheduleAnimation(animating ? (spinning ? 1.0 / 6 : 1.0) : nil)
        scheduleHaloExpiry(showsWork ? WorkMenuBarState.nextHaloExpiry(work.finishedAt, now: now) : nil)
    }

    private func updateContributions(_ button: NSStatusBarButton, glyph: ContributionsGlyph?, spin: Double) {
        let granularity = Granularity(rawValue: UserDefaults.standard.granularity) ?? .daily
        guard let snapshot = store.snapshot else {
            button.image = NSImage(systemSymbolName: "square.grid.3x3.fill", accessibilityDescription: "GitHub contributions")
            button.title = ""
            button.toolTip = nil
            button.setAccessibilityLabel(nil)
            return
        }
        let recent = Array(snapshot.periods(granularity).suffix(7))
        let current = recent.last?.count ?? 0
        button.image = MenuBarIcon.image(for: recent.map(\.level))
        var tip = granularity == .daily
            ? "\(current.contributionsLabel) today"
            : "\(current.contributionsLabel) so far this week"
        if let glyph {
            // One status glyph after the count, as a text attachment so it sits on the baseline.
            let font = NSFont.menuBarFont(ofSize: 0)
            let attachment = NSTextAttachment()
            attachment.image = WorkMenuBarIcon.glyph(glyph, spin: spin)
            attachment.bounds = NSRect(x: 0, y: (font.capHeight - 10) / 2, width: 10, height: 10)
            let title = NSMutableAttributedString(string: " \(current) ", attributes: [.font: font, .foregroundColor: NSColor.labelColor])
            title.append(NSAttributedString(attachment: attachment))
            button.attributedTitle = title
            tip += ". " + glyph.summary
        } else {
            button.title = " \(current)"
        }
        if button.toolTip != tip { button.toolTip = tip }
        button.setAccessibilityLabel(nil)
    }

    /// nil stops the timer. Spinner frames at 6 fps; a countdown alone ticks once a second.
    private func scheduleAnimation(_ interval: TimeInterval?) {
        guard let interval else {
            animationTimer?.invalidate()
            animationTimer = nil
            animationInterval = 0
            return
        }
        guard animationTimer == nil || animationInterval != interval else { return }
        animationTimer?.invalidate()
        animationInterval = interval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateButton() }
        }
        timer.tolerance = interval / 5
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }

    private func scheduleHaloExpiry(_ date: Date?) {
        guard date != haloDate else { return }
        haloDate = date
        haloTimer?.invalidate()
        haloTimer = nil
        guard let date else { return }
        let timer = Timer(fire: date.addingTimeInterval(0.1), interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.haloDate = nil
                self?.cachedWorkState = nil
                self?.updateButton()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        haloTimer = timer
    }

    @objc private func togglePanel() {
        if panel.isVisible {
            hidePanel()
        } else if Date.now.timeIntervalSince(lastHidden) > 0.3 {
            // Clicking the icon while open can resign key (hiding the panel) just before this action fires.
            showPanel()
        }
    }

    private func showPanel() {
        Task { await store.refreshIfStale() }
        work.refreshIfStale()
        reposition()
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        panel.invalidateShadow()
        statusItem.button?.highlight(true)
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.hidePanel() }
        }
    }

    private func hidePanel() {
        panel.orderOut(nil)
        statusItem.button?.highlight(false)
        lastHidden = .now
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
            self.clickMonitor = nil
        }
    }

    /// Centers the panel under the menu bar icon, keeping it on screen.
    private func reposition() {
        guard let button = statusItem.button, let buttonWindow = button.window else { return }
        let anchor = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = buttonWindow.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        let width = panel.frame.width
        let x = min(max(anchor.midX - width / 2, visible.minX + 8), visible.maxX - width - 8)
        panel.setFrameTopLeftPoint(NSPoint(x: x, y: anchor.minY - 6))
    }
}

final class GlassPanel: NSPanel {
    init(content: some View) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: PopoverView.width, height: 400),
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isMovable = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false

        // The SwiftUI content has a fixed size; size the panel once and never let SwiftUI resize the window.
        let host = NSHostingController(rootView: AnyView(content))
        host.sizingOptions = []
        contentViewController = host
        setContentSize(host.sizeThatFits(in: CGSize(width: PopoverView.width, height: .greatestFiniteMagnitude)))
    }

    override var canBecomeKey: Bool { true }  // needed for the token text field

    override func cancelOperation(_ sender: Any?) {  // Esc closes
        orderOut(nil)
    }
}
