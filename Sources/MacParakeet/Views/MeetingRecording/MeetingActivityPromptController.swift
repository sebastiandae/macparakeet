import AppKit
import SwiftUI

/// Outcome of the "Record this meeting?" prompt, fed back to the coordinator.
enum MeetingActivityPromptOutcome: Sendable {
    /// User chose Record (button or `.return`).
    case recordConfirmed
    /// User chose Not now (close-X, `.escape`, or the countdown ran out).
    case declined
    /// Coordinator called `close()` (signal cleared, identity changed, a
    /// recording started, the feature was turned off, …). No action should run.
    case programmaticClose
}

private final class PromptPanel: NSPanel {
    // Must be `true` for SwiftUI's `.keyboardShortcut(.return/.escape)` to fire
    // — they require the hosting window to be key. The `.nonactivatingPanel`
    // style mask keeps `orderFront` from stealing focus from the user's app.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Content view that reports pointer enter/exit. `.onHover` does not work on a
/// `.nonactivatingPanel` (documented pitfall) — only an AppKit `NSTrackingArea`
/// with `.activeAlways` fires reliably there. Used to pause the countdown while
/// the user is reading the prompt.
private final class PromptHoverView: NSView {
    var onHoverChange: ((Bool) -> Void)?
    private var hoverTrackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { onHoverChange?(true) }
    override func mouseExited(with event: NSEvent) { onHoverChange?(false) }
}

/// Owns the floating "Record this meeting?" panel (ADR-024 Phase C). Single
/// concurrent prompt — presenting a new one closes the previous with
/// `.programmaticClose`. Drives a paused-on-hover countdown that auto-dismisses
/// the prompt as `.declined` when it runs out; the view shows the matching
/// depleting bar.
@MainActor
final class MeetingActivityPromptController {
    private var panel: NSPanel?
    private var onOutcome: ((MeetingActivityPromptOutcome) -> Void)?

    private var countdown: MeetingActivityPromptCountdown?
    private var timer: Timer?
    private var autoDismissSeconds: TimeInterval = 20
    /// Real seconds elapsed, excluding paused (hovered) time.
    private var elapsed: TimeInterval = 0
    private var lastTickDate: Date?
    private var isPaused = false

    /// Whether a prompt is currently on screen.
    var isPresenting: Bool { panel != nil }

    func present(
        appLabel: String?,
        autoDismissSeconds: TimeInterval = 20,
        onOutcome: @escaping (MeetingActivityPromptOutcome) -> Void
    ) {
        // Replace any existing prompt — only one at a time.
        if panel != nil {
            finish(.programmaticClose)
        }

        self.onOutcome = onOutcome
        self.autoDismissSeconds = autoDismissSeconds

        let countdown = MeetingActivityPromptCountdown()
        self.countdown = countdown

        let view = MeetingActivityPromptView(
            appLabel: appLabel,
            onRecord: { [weak self] in self?.finish(.recordConfirmed) },
            onDecline: { [weak self] in self?.finish(.declined) },
            countdown: countdown
        )

        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: 360, height: 80)

        // Wrap the hosting view so an AppKit tracking area can pause the
        // countdown on hover (SwiftUI `.onHover` is inert on this panel).
        let container = PromptHoverView(frame: hosting.frame)
        container.autoresizesSubviews = true
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)
        container.onHoverChange = { [weak self] hovering in
            Task { @MainActor [weak self] in self?.setPaused(hovering) }
        }

        let panel = PromptPanel(
            contentRect: container.frame,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false  // SwiftUI renders its own shadow
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = container

        if let screen = Self.screenForPrompt() {
            let panelSize = hosting.fittingSize.width > 0
                ? hosting.fittingSize
                : NSSize(width: 360, height: 80)
            let frame = screen.visibleFrame
            let margin: CGFloat = 16
            let x = frame.maxX - panelSize.width - margin
            let y = frame.maxY - panelSize.height - margin
            panel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: panelSize), display: true)
        }

        panel.orderFrontRegardless()
        self.panel = panel

        startTimer()
    }

    /// Force-close any visible prompt without firing Record/Decline.
    func close() {
        guard panel != nil else { return }
        finish(.programmaticClose)
    }

    // MARK: - Countdown

    private func startTimer() {
        timer?.invalidate()
        elapsed = 0
        lastTickDate = Date()
        isPaused = false
        // ~30Hz keeps the bar smooth without much cost over a 20s window. Add
        // to `.common` so it keeps firing during menu / scroll tracking.
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func setPaused(_ paused: Bool) {
        isPaused = paused
    }

    private func tick() {
        guard let countdown, let last = lastTickDate else { return }
        let now = Date()
        // Advance real time only while not hovered; `lastTickDate` always moves
        // so resuming after a pause continues smoothly without a jump.
        if !isPaused {
            elapsed += now.timeIntervalSince(last)
        }
        lastTickDate = now
        countdown.remainingFraction = max(0, 1 - elapsed / autoDismissSeconds)
        if elapsed >= autoDismissSeconds {
            finish(.declined)
        }
    }

    /// Pick the screen the prompt should land on, matching the countdown toast:
    /// screen under the cursor first, then `NSScreen.main`, then the first
    /// connected screen.
    private static func screenForPrompt() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) {
            return screen
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func finish(_ outcome: MeetingActivityPromptOutcome) {
        let callback = onOutcome
        timer?.invalidate()
        timer = nil
        lastTickDate = nil
        countdown = nil
        panel?.orderOut(nil)
        panel = nil
        onOutcome = nil
        callback?(outcome)
    }
}
