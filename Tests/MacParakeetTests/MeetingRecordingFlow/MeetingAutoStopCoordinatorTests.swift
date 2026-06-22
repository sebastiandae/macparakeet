import XCTest
@testable import MacParakeet
@testable import MacParakeetCore
@testable import MacParakeetViewModels

@MainActor
final class MeetingAutoStopCoordinatorTests: XCTestCase {
    private typealias StopReason = MeetingAutoStopPolicy.StopReason

    private var defaults: UserDefaults!
    private var suiteName: String!
    private var settings: SettingsViewModel!
    private var recordingActive = true
    private var paused = false
    private var runningApps: Set<String> = ["us.zoom.xos"]
    private var audioHolders: Set<String> = []
    private var levels = MeetingAudioLevels(microphone: 0.5, system: 0.5)
    private var shownReasons: [StopReason] = []
    private var closeCount = 0
    private var stoppedReasons: [StopReason] = []
    private var countdownCallbacks: [StopReason: (MeetingCountdownToastOutcome) -> Void] = [:]

    override func setUp() {
        super.setUp()
        let suite = "com.macparakeet.tests.auto-stop.\(UUID().uuidString)"
        suiteName = suite
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        Telemetry.configure(NoOpTelemetryService())
        settings = SettingsViewModel(defaults: defaults)
        settings.meetingAutoStopEnabled = true
        recordingActive = true
        paused = false
        runningApps = ["us.zoom.xos"]
        audioHolders = []
        levels = MeetingAudioLevels(microphone: 0.5, system: 0.5)
        shownReasons = []
        closeCount = 0
        stoppedReasons = []
        countdownCallbacks = [:]
    }

    override func tearDown() {
        Telemetry.configure(NoOpTelemetryService())
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
        settings = nil
        super.tearDown()
    }

    private func makeCoordinator(
        appQuitGrace: TimeInterval = 15,
        silenceGrace: TimeInterval = 240,
        audioEndedGrace: TimeInterval = 10,
        acquisitionDwell: TimeInterval = 3,
        isPausedProvider: (@MainActor () async -> Bool)? = nil,
        audioLevelsProvider: (@MainActor () async -> MeetingAudioLevels)? = nil,
        onAutoStopConfirmed: (@MainActor (StopReason) -> Bool)? = nil
    ) -> MeetingAutoStopCoordinator {
        MeetingAutoStopCoordinator(
            settingsViewModel: settings,
            isRecordingActive: { [weak self] in self?.recordingActive ?? false },
            isPaused: { [weak self] in
                if let isPausedProvider {
                    return await isPausedProvider()
                }
                return self?.paused ?? false
            },
            runningMeetingAppsProvider: { [weak self] in self?.runningApps ?? [] },
            meetingAudioHoldersProvider: { [weak self] in self?.audioHolders ?? [] },
            audioLevelsProvider: { [weak self] in
                if let audioLevelsProvider {
                    return await audioLevelsProvider()
                }
                return self?.levels ?? MeetingAudioLevels()
            },
            onAutoStopConfirmed: { [weak self] reason in
                if let onAutoStopConfirmed {
                    return onAutoStopConfirmed(reason)
                }
                self?.stoppedReasons.append(reason)
                return true
            },
            showCountdown: { [weak self] reason, callback in
                self?.shownReasons.append(reason)
                self?.countdownCallbacks[reason] = callback
            },
            closeCountdown: { [weak self] in
                self?.closeCount += 1
            },
            featureEnabled: true,
            config: MeetingAutoStopPolicy.Config(
                appQuitEnabled: true,
                silenceEnabled: true,
                meetingAudioEndedEnabled: true,
                appQuitGraceSeconds: appQuitGrace,
                silenceGraceSeconds: silenceGrace,
                meetingAudioEndedGraceSeconds: audioEndedGrace
            ),
            pollInterval: 60,
            ownerAcquisitionDwellSeconds: acquisitionDwell
        )
    }

    /// Drives the owner-acquisition dwell: holds audio for one tick, then again
    /// after the dwell so `bundleID` is promoted to an audio owner.
    private func establishAudioOwner(
        _ coordinator: MeetingAutoStopCoordinator,
        bundleID: String,
        at start: Date,
        dwell: TimeInterval = 3
    ) async {
        audioHolders = [bundleID]
        await coordinator.testHook_forceEvaluate(now: start)
        await coordinator.testHook_forceEvaluate(now: start.addingTimeInterval(dwell))
    }

    private func waitForCountdownOutcome() async {
        for _ in 0..<5 {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func waitUntil(
        _ predicate: @escaping @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0..<20 {
            if predicate() { return }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for predicate", file: file, line: line)
    }

    func testAppQuitGraceShowsCountdownAfterContinuousGrace() async {
        let now = Date()
        let coordinator = makeCoordinator(appQuitGrace: 15)
        coordinator.recordingDidStart(now: now)
        runningApps = []

        await coordinator.testHook_recordAppTerminated(bundleID: "us.zoom.xos", now: now)
        XCTAssertTrue(shownReasons.isEmpty)

        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(14.9))
        XCTAssertTrue(shownReasons.isEmpty)

        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(15))
        XCTAssertEqual(shownReasons, [.meetingAppClosed(bundleID: "us.zoom.xos")])

        coordinator.stop()
    }

    func testGraceReversalCancelsAppQuitSignal() async {
        let now = Date()
        let coordinator = makeCoordinator(appQuitGrace: 15)
        coordinator.recordingDidStart(now: now)
        runningApps = []

        await coordinator.testHook_recordAppTerminated(bundleID: "us.zoom.xos", now: now)
        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(10))
        runningApps = ["us.zoom.xos"]
        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(11))
        runningApps = []
        await coordinator.testHook_recordAppTerminated(bundleID: "us.zoom.xos", now: now.addingTimeInterval(12))

        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(26.9))
        XCTAssertTrue(shownReasons.isEmpty)

        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(27))
        XCTAssertEqual(shownReasons, [.meetingAppClosed(bundleID: "us.zoom.xos")])

        coordinator.stop()
    }

    func testVetoSuppressesSameReasonForSession() async {
        let now = Date()
        let reason = StopReason.meetingAppClosed(bundleID: "us.zoom.xos")
        let coordinator = makeCoordinator(appQuitGrace: 0)
        coordinator.recordingDidStart(now: now)
        runningApps = []

        await coordinator.testHook_recordAppTerminated(bundleID: "us.zoom.xos", now: now)
        XCTAssertEqual(shownReasons, [reason])

        countdownCallbacks[reason]?(.userDismissed)
        XCTAssertEqual(coordinator.testHook_vetoedReasons, [reason])

        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(60))
        XCTAssertEqual(shownReasons, [reason])

        coordinator.stop()
    }

    func testToggleOffMidCountdownTearsDownSignals() async {
        let now = Date()
        let coordinator = makeCoordinator(appQuitGrace: 0)
        coordinator.start()
        runningApps = []

        await coordinator.testHook_recordAppTerminated(bundleID: "us.zoom.xos", now: now)
        XCTAssertNotNil(coordinator.testHook_countdownReason)
        XCTAssertTrue(coordinator.testHook_isSignalObservationActive)

        settings.meetingAutoStopEnabled = false
        await waitForCountdownOutcome()

        XCTAssertNil(coordinator.testHook_countdownReason)
        XCTAssertFalse(coordinator.testHook_isSignalObservationActive)
        XCTAssertGreaterThan(closeCount, 0)

        coordinator.stop()
    }

    func testCompletedCountdownDoesNotStopPausedRecording() async {
        let now = Date()
        let reason = StopReason.meetingAppClosed(bundleID: "us.zoom.xos")
        let coordinator = makeCoordinator(appQuitGrace: 0)
        coordinator.recordingDidStart(now: now)
        runningApps = []

        await coordinator.testHook_recordAppTerminated(bundleID: "us.zoom.xos", now: now)
        paused = true
        countdownCallbacks[reason]?(.completed)
        await waitForCountdownOutcome()

        XCTAssertTrue(stoppedReasons.isEmpty)

        coordinator.stop()
    }

    func testCompletedCountdownRevalidatesSignalBeforeStopping() async {
        let now = Date()
        let reason = StopReason.meetingAppClosed(bundleID: "us.zoom.xos")
        let coordinator = makeCoordinator(appQuitGrace: 0)
        coordinator.recordingDidStart(now: now)
        runningApps = []

        await coordinator.testHook_recordAppTerminated(bundleID: "us.zoom.xos", now: now)
        XCTAssertEqual(shownReasons, [reason])

        runningApps = ["us.zoom.xos"]
        countdownCallbacks[reason]?(.completed)
        await waitForCountdownOutcome()

        XCTAssertTrue(stoppedReasons.isEmpty)

        coordinator.stop()
    }

    func testCompletedCountdownDoesNotStopAfterRecordingBecomesInactive() async {
        let now = Date()
        let reason = StopReason.meetingAppClosed(bundleID: "us.zoom.xos")
        let coordinator = makeCoordinator(appQuitGrace: 0)
        coordinator.recordingDidStart(now: now)
        runningApps = []

        await coordinator.testHook_recordAppTerminated(bundleID: "us.zoom.xos", now: now)
        recordingActive = false
        countdownCallbacks[reason]?(.completed)
        await waitForCountdownOutcome()

        XCTAssertTrue(stoppedReasons.isEmpty)

        coordinator.stop()
    }

    func testVetoedClosedAppDoesNotHideLaterClosedApp() async {
        let now = Date()
        let faceTime = StopReason.meetingAppClosed(bundleID: "com.apple.FaceTime")
        let zoom = StopReason.meetingAppClosed(bundleID: "us.zoom.xos")
        let coordinator = makeCoordinator(appQuitGrace: 0)
        runningApps = ["com.apple.FaceTime", "us.zoom.xos"]
        coordinator.recordingDidStart(now: now)

        runningApps = []
        await coordinator.testHook_recordAppTerminated(bundleID: "com.apple.FaceTime", now: now)
        XCTAssertEqual(shownReasons, [faceTime])

        countdownCallbacks[faceTime]?(.userDismissed)
        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(1))

        XCTAssertEqual(shownReasons, [faceTime, zoom])

        coordinator.stop()
    }

    func testSuspendedCountdownCompletionDoesNotStopAfterToggleOff() async {
        let now = Date()
        let reason = StopReason.meetingAppClosed(bundleID: "us.zoom.xos")
        var suspendPause = false
        var isPausedCallCount = 0
        var releasePause = false
        let coordinator = makeCoordinator(
            appQuitGrace: 0,
            isPausedProvider: {
                if suspendPause {
                    isPausedCallCount += 1
                    while !releasePause {
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                }
                return false
            }
        )
        coordinator.recordingDidStart(now: now)
        runningApps = []

        await coordinator.testHook_recordAppTerminated(bundleID: "us.zoom.xos", now: now)
        XCTAssertEqual(shownReasons, [reason])

        suspendPause = true
        countdownCallbacks[reason]?(.completed)
        await waitUntil { isPausedCallCount > 0 }

        settings.meetingAutoStopEnabled = false
        await waitForCountdownOutcome()
        releasePause = true
        await waitForCountdownOutcome()

        XCTAssertTrue(stoppedReasons.isEmpty)

        coordinator.stop()
    }

    func testCompletedCountdownStopsExactlyOnceThroughFlowClosure() async {
        let now = Date()
        let reason = StopReason.meetingAppClosed(bundleID: "us.zoom.xos")
        let coordinator = makeCoordinator(appQuitGrace: 0)
        coordinator.recordingDidStart(now: now)
        runningApps = []

        await coordinator.testHook_recordAppTerminated(bundleID: "us.zoom.xos", now: now)
        countdownCallbacks[reason]?(.completed)
        countdownCallbacks[reason]?(.completed)
        await waitForCountdownOutcome()

        XCTAssertEqual(stoppedReasons, [reason])

        coordinator.stop()
    }

    func testCompletedCountdownCleansUpWhenStopFlowIsAlreadyInactive() async {
        let now = Date()
        let reason = StopReason.meetingAppClosed(bundleID: "us.zoom.xos")
        var stopAttemptCount = 0
        let coordinator = makeCoordinator(
            appQuitGrace: 0,
            onAutoStopConfirmed: { [weak self] _ in
                stopAttemptCount += 1
                self?.recordingActive = false
                return false
            }
        )
        coordinator.recordingDidStart(now: now)
        runningApps = []

        await coordinator.testHook_recordAppTerminated(bundleID: "us.zoom.xos", now: now)
        countdownCallbacks[reason]?(.completed)
        await waitForCountdownOutcome()

        XCTAssertEqual(stopAttemptCount, 1)
        XCTAssertFalse(coordinator.testHook_isSignalObservationActive)
        XCTAssertNil(coordinator.testHook_context)

        coordinator.stop()
    }

    func testRecordingDidEndClosesCountdownAndTearsDownSignals() async {
        let now = Date()
        let coordinator = makeCoordinator(appQuitGrace: 0)
        coordinator.recordingDidStart(now: now)
        runningApps = []

        await coordinator.testHook_recordAppTerminated(bundleID: "us.zoom.xos", now: now)
        XCTAssertNotNil(coordinator.testHook_countdownReason)
        XCTAssertTrue(coordinator.testHook_isSignalObservationActive)

        coordinator.recordingDidEnd()

        XCTAssertNil(coordinator.testHook_countdownReason)
        XCTAssertFalse(coordinator.testHook_isSignalObservationActive)
        XCTAssertGreaterThan(closeCount, 0)

        coordinator.stop()
    }

    func testSuspendedEvaluationDoesNotShowCountdownAfterRecordingEnds() async {
        let now = Date()
        var suspendAudioLevels = false
        var audioLevelsCallCount = 0
        var releaseAudioLevels = false
        let coordinator = makeCoordinator(
            appQuitGrace: 0,
            audioLevelsProvider: {
                if suspendAudioLevels {
                    audioLevelsCallCount += 1
                    while !releaseAudioLevels {
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                }
                return MeetingAudioLevels(microphone: 0.5, system: 0.5)
            }
        )
        coordinator.recordingDidStart(now: now)
        await waitForCountdownOutcome()
        runningApps = []
        suspendAudioLevels = true

        let evaluation = Task { @MainActor in
            await coordinator.testHook_recordAppTerminated(bundleID: "us.zoom.xos", now: now)
        }
        await waitUntil { audioLevelsCallCount > 0 }

        coordinator.recordingDidEnd()
        releaseAudioLevels = true
        await evaluation.value

        XCTAssertTrue(shownReasons.isEmpty)

        coordinator.stop()
    }

    func testSustainedSilenceShowsCountdownAtGrace() async {
        let now = Date()
        let coordinator = makeCoordinator(silenceGrace: 240)
        runningApps = []
        coordinator.recordingDidStart(now: now)
        levels = MeetingAudioLevels(microphone: 0, system: 0)

        await coordinator.testHook_forceEvaluate(now: now)
        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(239.9))
        XCTAssertTrue(shownReasons.isEmpty)

        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(240))
        XCTAssertEqual(shownReasons, [.prolongedSilence])

        coordinator.stop()
    }

    func testSignalReversalClosesVisibleCountdown() async {
        let now = Date()
        let coordinator = makeCoordinator(silenceGrace: 1)
        runningApps = []
        coordinator.recordingDidStart(now: now)
        levels = MeetingAudioLevels(microphone: 0, system: 0)

        await coordinator.testHook_forceEvaluate(now: now)
        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(1))
        XCTAssertEqual(shownReasons, [.prolongedSilence])

        levels = MeetingAudioLevels(microphone: 0.5, system: 0)
        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(2))

        XCTAssertNil(coordinator.testHook_countdownReason)
        XCTAssertGreaterThan(closeCount, 0)

        coordinator.stop()
    }

    // MARK: - Phase C: meetingAudioEnded (call ended while app stays open)

    func testAudioEndedShowsCountdownAfterGrace() async {
        let now = Date()
        let coordinator = makeCoordinator(audioEndedGrace: 10, acquisitionDwell: 3)
        coordinator.recordingDidStart(now: now)

        await establishAudioOwner(coordinator, bundleID: "us.zoom.xos", at: now, dwell: 3)
        XCTAssertEqual(coordinator.testHook_audioOwners, ["us.zoom.xos"])
        XCTAssertTrue(shownReasons.isEmpty)

        audioHolders = []
        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(4))
        XCTAssertTrue(shownReasons.isEmpty)

        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(13.9))
        XCTAssertTrue(shownReasons.isEmpty)

        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(14))
        XCTAssertEqual(shownReasons, [.meetingAudioEnded])

        coordinator.stop()
    }

    func testTransientAudioNeverBecomesOwner() async {
        let now = Date()
        let coordinator = makeCoordinator(acquisitionDwell: 3)
        coordinator.recordingDidStart(now: now)

        audioHolders = ["us.zoom.xos"]
        await coordinator.testHook_forceEvaluate(now: now)
        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(2))
        audioHolders = []
        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(2.5))

        XCTAssertTrue(coordinator.testHook_audioOwners.isEmpty)

        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(30))
        XCTAssertTrue(shownReasons.isEmpty)

        coordinator.stop()
    }

    func testAudioReacquiredWithinGraceCancelsStop() async {
        let now = Date()
        let coordinator = makeCoordinator(audioEndedGrace: 10, acquisitionDwell: 3)
        coordinator.recordingDidStart(now: now)

        await establishAudioOwner(coordinator, bundleID: "us.zoom.xos", at: now, dwell: 3)

        audioHolders = []
        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(4)) // grace starts; would fire at +14

        audioHolders = ["us.zoom.xos"]
        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(13)) // reacquired before +14

        XCTAssertTrue(shownReasons.isEmpty)
        XCTAssertNil(coordinator.testHook_countdownReason)

        coordinator.stop()
    }

    func testAudioReacquiredDuringAwaitDoesNotStop() async {
        let now = Date()
        var suspendLevels = false
        var releaseLevels = false
        var levelsCallCount = 0
        let coordinator = makeCoordinator(
            audioEndedGrace: 10,
            acquisitionDwell: 3,
            audioLevelsProvider: {
                if suspendLevels {
                    levelsCallCount += 1
                    while !releaseLevels {
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                }
                return MeetingAudioLevels(microphone: 0.5, system: 0.5)
            }
        )
        coordinator.recordingDidStart(now: now)

        await establishAudioOwner(coordinator, bundleID: "us.zoom.xos", at: now, dwell: 3)
        audioHolders = []
        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(4)) // grace starts; would fire at +14

        // Race: holders are [] when the tick begins, but reacquire while the
        // audio-levels await is suspended. Late sampling must see {zoom}.
        suspendLevels = true
        let evaluation = Task { @MainActor in
            await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(20))
        }
        await waitUntil { levelsCallCount > 0 }
        audioHolders = ["us.zoom.xos"]
        releaseLevels = true
        await evaluation.value

        XCTAssertTrue(shownReasons.isEmpty)
        XCTAssertNil(coordinator.testHook_countdownReason)

        coordinator.stop()
    }

    func testPerBundleVetoAllowsLaterDifferentApp() async {
        let now = Date()
        runningApps = ["us.zoom.xos", "com.microsoft.teams2"]
        let coordinator = makeCoordinator(audioEndedGrace: 0, acquisitionDwell: 3)
        coordinator.recordingDidStart(now: now)

        // Zoom call ends -> audio-ended fires -> user vetoes.
        await establishAudioOwner(coordinator, bundleID: "us.zoom.xos", at: now, dwell: 3)
        audioHolders = []
        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(4))
        XCTAssertEqual(shownReasons, [.meetingAudioEnded])

        countdownCallbacks[.meetingAudioEnded]?(.userDismissed)
        XCTAssertEqual(coordinator.testHook_vetoedAudioEndedOwners, ["us.zoom.xos"])
        XCTAssertFalse(coordinator.testHook_audioOwners.contains("us.zoom.xos"))

        // A later Teams call ends -> still fires (veto is per-bundle).
        await establishAudioOwner(coordinator, bundleID: "com.microsoft.teams2", at: now.addingTimeInterval(5), dwell: 3)
        audioHolders = []
        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(9))
        XCTAssertEqual(shownReasons, [.meetingAudioEnded, .meetingAudioEnded])

        // The vetoed Zoom never re-promotes to owner.
        audioHolders = ["us.zoom.xos"]
        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(10))
        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(13))
        XCTAssertFalse(coordinator.testHook_audioOwners.contains("us.zoom.xos"))

        coordinator.stop()
    }

    func testAppQuitTakesPrecedenceOverAudioEnded() async {
        let now = Date()
        let coordinator = makeCoordinator(appQuitGrace: 0, audioEndedGrace: 0, acquisitionDwell: 3)
        coordinator.recordingDidStart(now: now)

        await establishAudioOwner(coordinator, bundleID: "us.zoom.xos", at: now, dwell: 3)

        // Zoom both quits and releases audio: app-quit is the reason shown.
        audioHolders = []
        runningApps = []
        await coordinator.testHook_recordAppTerminated(bundleID: "us.zoom.xos", now: now.addingTimeInterval(4))

        XCTAssertEqual(shownReasons, [.meetingAppClosed(bundleID: "us.zoom.xos")])

        coordinator.stop()
    }

    func testCompletedAudioEndedCountdownStopsRecording() async {
        let now = Date()
        let coordinator = makeCoordinator(audioEndedGrace: 0, acquisitionDwell: 3)
        coordinator.recordingDidStart(now: now)

        await establishAudioOwner(coordinator, bundleID: "us.zoom.xos", at: now, dwell: 3)
        audioHolders = []
        await coordinator.testHook_forceEvaluate(now: now.addingTimeInterval(4))
        XCTAssertEqual(shownReasons, [.meetingAudioEnded])

        countdownCallbacks[.meetingAudioEnded]?(.completed)
        await waitForCountdownOutcome()

        XCTAssertEqual(stoppedReasons, [.meetingAudioEnded])

        coordinator.stop()
    }

    func testDedicatedAudioHoldersFiltersToDedicatedTier() {
        let snapshot = ProcessAudioSnapshot(processes: [
            AudioProcessActivity(pid: 1, bundleID: "us.zoom.xos", isRunningInput: false, isRunningOutput: true),
            AudioProcessActivity(pid: 2, bundleID: "com.tinyspeck.slackmacgap", isRunningInput: true, isRunningOutput: true),
            AudioProcessActivity(pid: 3, bundleID: "com.google.Chrome", isRunningInput: true, isRunningOutput: false),
            AudioProcessActivity(pid: 4, bundleID: "com.apple.Music", isRunningInput: false, isRunningOutput: true),
            AudioProcessActivity(pid: 5, bundleID: nil, isRunningInput: true, isRunningOutput: false),
            AudioProcessActivity(pid: 6, bundleID: "us.zoom.xos", isRunningInput: false, isRunningOutput: false),
        ])

        XCTAssertEqual(
            MeetingAutoStopCoordinator.dedicatedAudioHolders(in: snapshot),
            ["us.zoom.xos"]
        )
    }
}
