import XCTest
@testable import MacParakeetCore

final class AudioProcessActivityCollectorTests: XCTestCase {
    /// A process-list callback that arrives with no active handler (e.g. one
    /// already queued on the listener queue when `stop()` ran) must be dropped
    /// by the generation/handler guard — it must not re-install per-process
    /// listeners and resurrect a torn-down observation. Mirrors the lifecycle
    /// guard `CameraActivityCollector` already has.
    func testProcessListCallbackWithoutActiveHandlerDoesNotInstallListeners() {
        let collector = AudioProcessActivityCollector(
            selfProcessID: 999_999,
            selfBundleID: "com.macparakeet.test.self"
        )

        // Never started: snapshotHandler is nil, so the guard should bail out
        // before refreshing listeners regardless of what audio processes the
        // host currently has.
        collector.testHook_simulateProcessListChanged()

        XCTAssertEqual(
            collector.testHook_listenerCount,
            0,
            "A process-list callback with no active handler must not install listeners"
        )
    }

    /// `stop()` is idempotent and leaves no listeners installed; a callback
    /// that fires afterwards stays a no-op.
    func testStopLeavesNoListenersAndCallbacksStayInert() {
        let collector = AudioProcessActivityCollector(
            selfProcessID: 999_999,
            selfBundleID: "com.macparakeet.test.self"
        )

        collector.stop()
        collector.stop()
        collector.testHook_simulateProcessListChanged()

        XCTAssertEqual(collector.testHook_listenerCount, 0)
    }
}
