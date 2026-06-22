import XCTest
@testable import MacParakeet
@testable import MacParakeetCore
@testable import MacParakeetViewModels

@MainActor
final class MeetingActivityDetectionCoordinatorTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var settings: SettingsViewModel!
    private var source: FakeSignalSource!
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private var recordingActive = false
    private var calendarPromptVisible = false
    private var shownPrompts: [String?] = []
    private var promptCallbacks: [(MeetingActivityPromptOutcome) -> Void] = []
    private var closeCount = 0
    private var startResult: Int? = 1
    private var startCalls = 0

    override func setUp() {
        super.setUp()
        let suite = "com.macparakeet.tests.activity-detect.\(UUID().uuidString)"
        suiteName = suite
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        Telemetry.configure(NoOpTelemetryService())
        settings = SettingsViewModel(defaults: defaults)
        settings.meetingActivityDetectionMode = .prompt
        source = FakeSignalSource()
        clock = Date(timeIntervalSince1970: 1_800_000_000)
        recordingActive = false
        calendarPromptVisible = false
        shownPrompts = []
        promptCallbacks = []
        closeCount = 0
        startResult = 1
        startCalls = 0
    }

    override func tearDown() {
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
        settings = nil
        source = nil
        super.tearDown()
    }

    private func makeCoordinator(dwellSeconds: TimeInterval = 3) -> MeetingActivityDetectionCoordinator {
        MeetingActivityDetectionCoordinator(
            settingsViewModel: settings,
            isRecordingActive: { [weak self] in self?.recordingActive ?? false },
            isCalendarAutomationPromptVisible: { [weak self] in self?.calendarPromptVisible ?? false },
            onRecordConfirmed: { [weak self] in
                self?.startCalls += 1
                return self?.startResult
            },
            signalSource: source,
            presentPrompt: { [weak self] appLabel, onOutcome in
                self?.shownPrompts.append(appLabel)
                self?.promptCallbacks.append(onOutcome)
            },
            closePrompt: { [weak self] in self?.closeCount += 1 },
            featureEnabled: true,
            config: MeetingActivityDetector.Config(candidateDwellSeconds: dwellSeconds),
            now: { [weak self] in self?.clock ?? Date() },
            // Large so the real RunLoop timer never fires inside a synchronous
            // test — evaluation is driven manually via emit/forceEvaluate.
            dwellPollInterval: 3600,
            sessionIdleGapSeconds: 8
        )
    }

    private func zoomSignal() -> ActivitySignalSnapshot {
        ActivitySignalSnapshot(audio: ProcessAudioSnapshot(processes: [
            AudioProcessActivity(pid: 100, bundleID: "us.zoom.xos", isRunningInput: true, isRunningOutput: false),
        ]))
    }

    private func emptySignal() -> ActivitySignalSnapshot {
        ActivitySignalSnapshot(audio: ProcessAudioSnapshot(processes: []))
    }

    private func advance(_ seconds: TimeInterval) {
        clock = clock.addingTimeInterval(seconds)
    }

    // MARK: - Tests

    func testZoomBelowDwellDoesNotPromptThenPromptsAfterDwell() {
        source.signal = zoomSignal()
        let coordinator = makeCoordinator()
        coordinator.start()  // evaluates once at t0 — sets candidate, no prompt

        XCTAssertTrue(shownPrompts.isEmpty)
        XCTAssertEqual(coordinator.testHook_candidateIdentity, MeetingIdentity(source: .app, app: .zoom))

        advance(2)
        coordinator.testHook_forceEvaluate()
        XCTAssertTrue(shownPrompts.isEmpty, "still under dwell")

        advance(1.1)  // total 3.1s ≥ dwell
        coordinator.testHook_forceEvaluate()
        XCTAssertEqual(shownPrompts, ["Zoom"])
        XCTAssertEqual(coordinator.testHook_promptedIdentity, MeetingIdentity(source: .app, app: .zoom))

        coordinator.stop()
    }

    func testNotNowSuppressesSameSessionButRepromptsAfterIdleGap() {
        source.signal = zoomSignal()
        let coordinator = makeCoordinator()
        coordinator.start()
        advance(3.1)
        coordinator.testHook_forceEvaluate()
        XCTAssertEqual(shownPrompts.count, 1)

        // Decline.
        promptCallbacks.last?(.declined)
        XCTAssertNil(coordinator.testHook_promptedIdentity)

        // Same session, mic still active → no re-prompt.
        advance(3.1)
        coordinator.testHook_forceEvaluate()
        XCTAssertEqual(shownPrompts.count, 1, "declined identity stays suppressed in the same session")

        // Mic goes idle, then a real gap passes, then a new call starts.
        source.emit(emptySignal())
        advance(9)  // > sessionIdleGapSeconds
        source.emit(zoomSignal())
        advance(3.1)
        coordinator.testHook_forceEvaluate()
        XCTAssertEqual(shownPrompts.count, 2, "a new mic session re-prompts after the idle gap")

        coordinator.stop()
    }

    func testActiveRecordingDoesNotDetect() {
        recordingActive = true
        source.signal = zoomSignal()
        let coordinator = makeCoordinator()
        coordinator.start()

        XCTAssertFalse(coordinator.testHook_isDetecting)
        XCTAssertEqual(source.startCount, 0)
        XCTAssertTrue(shownPrompts.isEmpty)
        coordinator.stop()
    }

    func testCalendarPromptVisibleDoesNotDetect() {
        calendarPromptVisible = true
        source.signal = zoomSignal()
        let coordinator = makeCoordinator()
        coordinator.start()

        XCTAssertFalse(coordinator.testHook_isDetecting)
        XCTAssertTrue(shownPrompts.isEmpty)
        coordinator.stop()
    }

    func testModeOffDoesNotObserve() {
        settings.meetingActivityDetectionMode = .off
        source.signal = zoomSignal()
        let coordinator = makeCoordinator()
        coordinator.start()

        XCTAssertFalse(coordinator.testHook_isDetecting)
        XCTAssertEqual(source.startCount, 0)
        coordinator.stop()
    }

    func testBusyConfirmKeepsCandidateAndDoesNotClaimConfirmed() {
        startResult = nil  // meeting flow busy/rejected
        source.signal = zoomSignal()
        let coordinator = makeCoordinator()
        coordinator.start()
        advance(3.1)
        coordinator.testHook_forceEvaluate()
        XCTAssertEqual(shownPrompts.count, 1)

        promptCallbacks.last?(.recordConfirmed)

        XCTAssertEqual(startCalls, 1)
        XCTAssertNil(coordinator.testHook_promptedIdentity)
        XCTAssertEqual(
            coordinator.testHook_candidateIdentity,
            MeetingIdentity(source: .app, app: .zoom),
            "busy start keeps the candidate for a later retry"
        )
        coordinator.stop()
    }

    func testRecordConfirmedStartsRecordingAndClearsCandidate() {
        startResult = 7  // success
        source.signal = zoomSignal()
        let coordinator = makeCoordinator()
        coordinator.start()
        advance(3.1)
        coordinator.testHook_forceEvaluate()

        promptCallbacks.last?(.recordConfirmed)

        XCTAssertEqual(startCalls, 1)
        XCTAssertNil(coordinator.testHook_promptedIdentity)
        XCTAssertNil(coordinator.testHook_candidateIdentity)
        coordinator.stop()
    }

    func testSignalClearedClosesPromptAndCandidate() {
        source.signal = zoomSignal()
        let coordinator = makeCoordinator()
        coordinator.start()
        advance(3.1)
        coordinator.testHook_forceEvaluate()
        XCTAssertEqual(shownPrompts.count, 1)

        source.emit(emptySignal())  // mic released

        XCTAssertGreaterThanOrEqual(closeCount, 1)
        XCTAssertNil(coordinator.testHook_promptedIdentity)
        XCTAssertNil(coordinator.testHook_candidateIdentity)
        coordinator.stop()
    }

    func testAutoStartModeIsClampedToPromptBehavior() {
        settings.meetingActivityDetectionMode = .autoStart  // clamped to .prompt by the VM
        XCTAssertEqual(settings.meetingActivityDetectionMode, .prompt)

        source.signal = zoomSignal()
        let coordinator = makeCoordinator()
        coordinator.start()
        advance(3.1)
        coordinator.testHook_forceEvaluate()

        // Prompt-only behavior: a prompt is shown, recording is NOT auto-started.
        XCTAssertEqual(shownPrompts, ["Zoom"])
        XCTAssertEqual(startCalls, 0)
        coordinator.stop()
    }
}

@MainActor
private final class FakeSignalSource: MeetingActivitySignalSource {
    var signal: ActivitySignalSnapshot
    var startCount = 0
    var stopCount = 0
    private var onChange: (@MainActor () -> Void)?

    init(signal: ActivitySignalSnapshot = ActivitySignalSnapshot(audio: ProcessAudioSnapshot(processes: []))) {
        self.signal = signal
    }

    func start(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        startCount += 1
    }

    func stop() {
        onChange = nil
        stopCount += 1
    }

    func currentSignal() -> ActivitySignalSnapshot { signal }

    /// Update the snapshot and notify the coordinator, simulating a collector callback.
    func emit(_ newSignal: ActivitySignalSnapshot) {
        signal = newSignal
        onChange?()
    }
}
