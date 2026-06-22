import AppKit
import MacParakeetCore
import MacParakeetViewModels
import OSLog

/// Source of the fused activity signal (mic/camera/frontmost). Abstracted so
/// the coordinator can be tested without real CoreAudio/CoreMediaIO listeners.
@MainActor
protocol MeetingActivitySignalSource: AnyObject {
    /// Begin observing. `onChange` is invoked on the main actor whenever the
    /// underlying signal changes.
    func start(onChange: @escaping @MainActor () -> Void)
    func stop()
    /// The latest fused snapshot (cheap; reads cached collector state).
    func currentSignal() -> ActivitySignalSnapshot
}

/// Live signal source backed by the ADR-024 collectors. Owns the audio-process
/// and camera collectors, caches their latest state, and fuses in the frontmost
/// app. Browser tab-URL detection is deferred (ADR-024), so
/// `recognizedMeetingURLBundleIDs` is always empty here.
@MainActor
final class LiveMeetingActivitySignalSource: MeetingActivitySignalSource {
    private let audioCollector = AudioProcessActivityCollector()
    private let cameraCollector = CameraActivityCollector()
    private var latestAudio = ProcessAudioSnapshot(processes: [])
    private var latestCamera = false
    private var onChange: (@MainActor () -> Void)?

    func start(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        latestAudio = audioCollector.snapshot()
        latestCamera = cameraCollector.cameraRunning()

        audioCollector.start { [weak self] snapshot in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.latestAudio = snapshot
                self.onChange?()
            }
        }
        cameraCollector.start { [weak self] running in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.latestCamera = running
                self.onChange?()
            }
        }
    }

    func stop() {
        audioCollector.stop()
        cameraCollector.stop()
        onChange = nil
    }

    func currentSignal() -> ActivitySignalSnapshot {
        // Re-query CoreAudio/CoreMediaIO directly rather than returning the
        // listener-fed cache. CoreAudio property-listener callbacks are heavily
        // coalesced/delayed by the system (observed ~20 s late against a live
        // Zoom call), so a cached read lags reality. A fresh scan is cheap
        // (~tens of process objects, a few property reads each) and lets the
        // coordinator's safety-net poll detect a meeting within one poll tick
        // regardless of when the listeners decide to fire. The cache + onChange
        // path is kept only as an early-trigger fast path when they do fire.
        latestAudio = audioCollector.snapshot()
        latestCamera = cameraCollector.cameraRunning()
        return ActivitySignalSnapshot(
            audio: latestAudio,
            cameraRunning: latestCamera,
            frontmostBundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
            recognizedMeetingURLBundleIDs: []
        )
    }
}

/// ADR-024 Phase C app-layer owner. While the feature is on (`.prompt` mode)
/// and no recording is active, it fuses the activity signal, runs the pure
/// `MeetingActivityDetector`, and surfaces a non-nagging "Record this meeting?"
/// prompt. Collectors and the dwell timer exist only while detecting, so idle
/// cost stays ~0% (ADR-024 invariant).
@MainActor
final class MeetingActivityDetectionCoordinator {
    private let settingsViewModel: SettingsViewModel
    private let isRecordingActive: @MainActor () -> Bool
    private let isCalendarAutomationPromptVisible: @MainActor () -> Bool
    private let onRecordConfirmed: @MainActor () -> Int?
    private let signalSource: MeetingActivitySignalSource
    private let presentPrompt: @MainActor (_ appLabel: String?, _ onOutcome: @escaping (MeetingActivityPromptOutcome) -> Void) -> Void
    private let closePrompt: @MainActor () -> Void
    private let featureEnabled: Bool
    /// Base config; `mode` is overridden live from settings each evaluation.
    private let baseConfig: MeetingActivityDetector.Config
    private let now: @MainActor () -> Date
    private let dwellPollInterval: TimeInterval
    private let sessionIdleGapSeconds: TimeInterval
    /// Short backoff after a busy/rejected start so we don't re-prompt every
    /// dwell tick while the meeting flow is momentarily unavailable.
    private let busyRetryBackoffSeconds: TimeInterval
    private let logger = Logger(subsystem: "com.macparakeet", category: "MeetingActivityDetection")

    private var candidate: MeetingActivityDetector.Candidate?
    private var suppressedIdentities: [MeetingIdentity: Date] = [:]
    private var promptedIdentity: MeetingIdentity?
    private var lastExternalMicActiveAt: Date?
    private var isObserving = false

    nonisolated(unsafe) private var settingsObserver: NSObjectProtocol?
    nonisolated(unsafe) private var frontmostObserver: NSObjectProtocol?
    nonisolated(unsafe) private var dwellTimer: Timer?

    init(
        settingsViewModel: SettingsViewModel,
        isRecordingActive: @escaping @MainActor () -> Bool,
        isCalendarAutomationPromptVisible: @escaping @MainActor () -> Bool = { false },
        onRecordConfirmed: @escaping @MainActor () -> Int?,
        signalSource: MeetingActivitySignalSource? = nil,
        promptController: MeetingActivityPromptController? = nil,
        presentPrompt: (@MainActor (_ appLabel: String?, _ onOutcome: @escaping (MeetingActivityPromptOutcome) -> Void) -> Void)? = nil,
        closePrompt: (@MainActor () -> Void)? = nil,
        featureEnabled: Bool = AppFeatures.meetingActivityDetectionEnabled,
        config: MeetingActivityDetector.Config = .default,
        now: @escaping @MainActor () -> Date = { Date() },
        dwellPollInterval: TimeInterval = 1.0,
        sessionIdleGapSeconds: TimeInterval = 8,
        busyRetryBackoffSeconds: TimeInterval = 15
    ) {
        self.settingsViewModel = settingsViewModel
        self.isRecordingActive = isRecordingActive
        self.isCalendarAutomationPromptVisible = isCalendarAutomationPromptVisible
        self.onRecordConfirmed = onRecordConfirmed
        self.signalSource = signalSource ?? LiveMeetingActivitySignalSource()
        let promptController = promptController ?? MeetingActivityPromptController()
        self.presentPrompt = presentPrompt ?? { appLabel, onOutcome in
            promptController.present(appLabel: appLabel, onOutcome: onOutcome)
        }
        self.closePrompt = closePrompt ?? { promptController.close() }
        self.featureEnabled = featureEnabled
        self.baseConfig = config
        self.now = now
        self.dwellPollInterval = dwellPollInterval
        self.sessionIdleGapSeconds = sessionIdleGapSeconds
        self.busyRetryBackoffSeconds = busyRetryBackoffSeconds
    }

    deinit {
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
        }
        if let frontmostObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(frontmostObserver)
        }
        dwellTimer?.invalidate()
    }

    // MARK: - Lifecycle

    func start() {
        guard featureEnabled, AppFeatures.meetingRecordingEnabled else { return }
        registerSettingsObserver()
        refreshObservation()
        logger.info("Meeting activity detection coordinator started")
    }

    func stop() {
        stopObserving()
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
            self.settingsObserver = nil
        }
        logger.info("Meeting activity detection coordinator stopped")
    }

    /// Detection no-ops while a recording is active — pause it.
    func recordingDidStart() {
        stopObserving()
    }

    /// Resume detection (if still applicable) once a recording ends.
    func recordingDidEnd() {
        refreshObservation()
    }

    private var shouldDetect: Bool {
        featureEnabled
            && settingsViewModel.meetingActivityDetectionMode != .off
            && !isRecordingActive()
            && !isCalendarAutomationPromptVisible()
    }

    private func refreshObservation() {
        if shouldDetect {
            startObserving()
        } else {
            stopObserving()
        }
    }

    private func registerSettingsObserver() {
        guard settingsObserver == nil else { return }
        settingsObserver = NotificationCenter.default.addObserver(
            forName: .macParakeetMeetingActivityDetectionDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshObservation() }
        }
    }

    private func startObserving() {
        guard !isObserving else { return }
        isObserving = true
        candidate = nil
        promptedIdentity = nil
        lastExternalMicActiveAt = nil
        registerFrontmostObserver()
        signalSource.start(onChange: { [weak self] in self?.evaluate() })
        evaluate()
    }

    private func stopObserving() {
        guard isObserving else {
            // Even when not observing, make sure no stray prompt lingers.
            if promptedIdentity != nil { closePrompt(); promptedIdentity = nil }
            return
        }
        isObserving = false
        signalSource.stop()
        if let frontmostObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(frontmostObserver)
            self.frontmostObserver = nil
        }
        stopDwellTimer()
        if promptedIdentity != nil { closePrompt() }
        promptedIdentity = nil
        candidate = nil
        // suppressedIdentities is intentionally preserved across observe cycles;
        // it is reset on a genuine new mic session (idle-gap) and entries
        // expire via their cooldown.
    }

    private func registerFrontmostObserver() {
        guard frontmostObserver == nil else { return }
        frontmostObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.evaluate() }
        }
    }

    // MARK: - Evaluation

    private func evaluate() {
        guard isObserving else { return }
        let now = self.now()

        guard shouldDetect else {
            stopObserving()
            return
        }

        pruneExpiredSuppressions(now: now)

        let signal = signalSource.currentSignal()
        let config = currentConfig()

        // Session boundary (idle-gap): a fresh mic session after a real gap
        // forgets prior declines and any stale candidate, so a genuinely new
        // call asks again while a brief device blip does not.
        if !signal.audio.inputHolders.isEmpty {
            if let last = lastExternalMicActiveAt, now.timeIntervalSince(last) >= sessionIdleGapSeconds {
                suppressedIdentities.removeAll()
                candidate = nil
            }
            lastExternalMicActiveAt = now
        }

        // Evaluate against the *previous* candidate (pure detector contract),
        // then advance the candidate for the next tick.
        let events = MeetingActivityDetector.evaluate(
            signal: signal,
            now: now,
            config: config,
            activeRecording: false,
            candidate: candidate,
            suppressedIdentities: suppressedIdentities
        )
        advanceCandidate(for: signal, config: config, now: now)

        for event in events {
            switch event {
            case .promptToRecord(let identity), .autoStartDue(let identity):
                // Phase C is prompt-only: `.autoStartDue` is treated like a
                // prompt (settings already clamps `.autoStart`, this is belt
                // and suspenders).
                showPromptIfNeeded(for: identity)
            case .signalCleared:
                if promptedIdentity != nil {
                    closePrompt()
                    promptedIdentity = nil
                }
            }
        }

        syncDwellTimer()
    }

    private func advanceCandidate(
        for signal: ActivitySignalSnapshot,
        config: MeetingActivityDetector.Config,
        now: Date
    ) {
        guard let identity = MeetingActivityDetector.candidateIdentity(for: signal, config: config) else {
            candidate = nil
            return
        }
        if candidate?.identity != identity {
            candidate = MeetingActivityDetector.Candidate(identity: identity, since: now)
        }
    }

    private func showPromptIfNeeded(for identity: MeetingIdentity) {
        guard promptedIdentity != identity else { return }
        guard !isCalendarAutomationPromptVisible() else { return }
        promptedIdentity = identity
        logger.info("meeting_activity_prompt_shown source=\(identity.source.rawValue, privacy: .public)")
        presentPrompt(appLabel(for: identity)) { [weak self] outcome in
            self?.handlePromptOutcome(outcome, identity: identity)
        }
    }

    private func handlePromptOutcome(_ outcome: MeetingActivityPromptOutcome, identity: MeetingIdentity) {
        switch outcome {
        case .programmaticClose:
            return  // We initiated the close; state already managed by caller.
        case .recordConfirmed:
            guard promptedIdentity == identity else { return }
            promptedIdentity = nil
            if onRecordConfirmed() != nil {
                // Recording is starting; recordingDidStart() will stop us.
                candidate = nil
            } else {
                // Busy/rejected: keep the candidate so a later tick can retry,
                // but back off briefly so we don't re-prompt every dwell tick.
                suppressedIdentities[identity] = now().addingTimeInterval(busyRetryBackoffSeconds)
            }
        case .declined:
            guard promptedIdentity == identity else { return }
            promptedIdentity = nil
            suppressedIdentities[identity] = now().addingTimeInterval(baseConfig.declineCooldownSeconds)
        }
        syncDwellTimer()
    }

    private func currentConfig() -> MeetingActivityDetector.Config {
        MeetingActivityDetector.Config(
            mode: settingsViewModel.meetingActivityDetectionMode,
            candidateDwellSeconds: baseConfig.candidateDwellSeconds,
            declineCooldownSeconds: baseConfig.declineCooldownSeconds,
            browserRequiresMeetingURL: baseConfig.browserRequiresMeetingURL
        )
    }

    private func pruneExpiredSuppressions(now: Date) {
        suppressedIdentities = suppressedIdentities.filter { $0.value > now }
    }

    private func appLabel(for identity: MeetingIdentity) -> String? {
        switch identity.app {
        case .zoom: return "Zoom"
        case .teams: return "Microsoft Teams"
        case .webex: return "Webex"
        case .slack: return "Slack"
        case .facetime: return "FaceTime"
        case .browser: return "Browser"
        case nil: return nil
        }
    }

    // MARK: - Observe poll (safety net against coalesced CoreAudio listeners)

    /// The poll runs the whole time we're observing — not only while a
    /// candidate is pending. CoreAudio property-listener delivery is delayed
    /// enough that, without a timed re-scan, the first candidate could be
    /// seeded tens of seconds after a meeting actually starts. A coarse
    /// re-`evaluate()` (each tick takes a fresh signal scan) bounds detection
    /// latency to ~one poll tick + the candidate dwell. Cost is negligible: a
    /// handful of CoreAudio property reads at ~1 Hz, and the poll exists only
    /// while the feature is on, not recording, and no calendar countdown is up.
    private func syncDwellTimer() {
        if isObserving {
            startDwellTimerIfNeeded()
        } else {
            stopDwellTimer()
        }
    }

    private func startDwellTimerIfNeeded() {
        guard dwellTimer == nil else { return }
        let timer = Timer(timeInterval: dwellPollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.evaluate() }
        }
        RunLoop.main.add(timer, forMode: .common)
        dwellTimer = timer
    }

    private func stopDwellTimer() {
        dwellTimer?.invalidate()
        dwellTimer = nil
    }
}

// MARK: - Test seams

extension MeetingActivityDetectionCoordinator {
    var testHook_isDetecting: Bool { isObserving }

    var testHook_promptedIdentity: MeetingIdentity? { promptedIdentity }

    var testHook_candidateIdentity: MeetingIdentity? { candidate?.identity }

    var testHook_suppressedIdentities: [MeetingIdentity: Date] { suppressedIdentities }

    func testHook_forceEvaluate() {
        evaluate()
    }

    func testHook_handlePromptOutcome(_ outcome: MeetingActivityPromptOutcome, identity: MeetingIdentity) {
        handlePromptOutcome(outcome, identity: identity)
    }
}
