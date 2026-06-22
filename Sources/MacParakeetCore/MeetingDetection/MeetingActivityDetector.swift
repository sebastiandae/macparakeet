import Foundation

public enum MeetingActivityDetector {
    public struct Config: Sendable, Equatable {
        public var mode: MeetingActivityDetectionMode
        public var candidateDwellSeconds: TimeInterval
        public var declineCooldownSeconds: TimeInterval
        /// When `true`, a browser only counts as a meeting if a recognized
        /// meeting URL is present — frontmost+mic alone is too weak (web
        /// dictation, voice recorders, language sites, WebRTC tests all hold
        /// the mic while frontmost). Until browser-URL detection ships
        /// (ADR-024 deferred), this keeps browsers from prompting at all.
        public var browserRequiresMeetingURL: Bool

        public init(
            mode: MeetingActivityDetectionMode = .off,
            candidateDwellSeconds: TimeInterval = 3.0,
            declineCooldownSeconds: TimeInterval = 30 * 60,
            browserRequiresMeetingURL: Bool = true
        ) {
            self.mode = mode
            self.candidateDwellSeconds = candidateDwellSeconds
            self.declineCooldownSeconds = declineCooldownSeconds
            self.browserRequiresMeetingURL = browserRequiresMeetingURL
        }

        public static let `default` = Config()
    }

    public enum DetectionEvent: Sendable, Equatable {
        case promptToRecord(MeetingIdentity)
        case autoStartDue(MeetingIdentity)
        case signalCleared
    }

    public struct Candidate: Sendable, Equatable {
        public let identity: MeetingIdentity
        public let since: Date

        public init(identity: MeetingIdentity, since: Date) {
            self.identity = identity
            self.since = since
        }
    }

    public static func evaluate(
        signal: ActivitySignalSnapshot,
        now: Date,
        config: Config,
        activeRecording: Bool,
        candidate: Candidate?,
        suppressedIdentities: [MeetingIdentity: Date]
    ) -> [DetectionEvent] {
        guard !activeRecording, config.mode != .off else {
            return candidate == nil ? [] : [.signalCleared]
        }

        guard let identity = candidateIdentity(for: signal, config: config) else {
            return candidate == nil ? [] : [.signalCleared]
        }

        if let candidate, candidate.identity != identity {
            return [.signalCleared]
        }

        if let suppressedUntil = suppressedIdentities[identity], suppressedUntil > now {
            return candidate == nil ? [] : [.signalCleared]
        }

        let stableSince = candidate?.since ?? now
        guard now.timeIntervalSince(stableSince) >= config.candidateDwellSeconds else {
            return []
        }

        switch config.mode {
        case .off:
            return []
        case .prompt:
            return [.promptToRecord(identity)]
        case .autoStart:
            return [.autoStartDue(identity)]
        }
    }

    public static func candidateIdentity(
        for signal: ActivitySignalSnapshot,
        config: Config = .default
    ) -> MeetingIdentity? {
        // A dedicated meeting app running audio in *either* direction is a
        // strong meeting signal: it covers muted participants, whose mic stays
        // idle while the meeting's incoming audio plays through output. So this
        // is checked first, without requiring any mic input holder. Chat and
        // browser tiers stay mic-gated inside `recognizedMeetingApp`.
        if let app = recognizedMeetingApp(for: signal, config: config) {
            return MeetingIdentity(source: .app, app: app)
        }

        // Camera fallback, but only when a non-browser app holds the mic. A
        // browser holding the mic without a recognized meeting URL is a hard
        // negative (web dictation, voice recorders, …) — it must not fall
        // through to a `.camera` identity just because the camera is on.
        if signal.cameraRunning, hasNonBrowserInputHolder(signal) {
            return MeetingIdentity(source: .camera, app: nil)
        }

        return nil
    }

    private static func hasNonBrowserInputHolder(_ signal: ActivitySignalSnapshot) -> Bool {
        signal.audio.inputHolders.contains { process in
            guard let bundleID = process.bundleID else { return true }
            return !MeetingAppRegistry.isBrowser(bundleID: bundleID)
        }
    }

    private static func recognizedMeetingApp(
        for signal: ActivitySignalSnapshot,
        config: Config
    ) -> MeetingApp? {
        let inputHolders = signal.audio.inputHolders
        let outputPIDs = Set(signal.audio.outputHolders.map(\.pid))

        // Dedicated tier qualifies on input OR output (covers muted
        // participants — see `candidateIdentity`). Transient output, e.g. a
        // Teams notification chime, is filtered upstream by the candidate dwell:
        // only sustained meeting audio survives long enough to prompt.
        let dedicated = (inputHolders + signal.audio.outputHolders).compactMap { process -> MeetingApp? in
            guard let bundleID = process.bundleID,
                  let descriptor = MeetingAppRegistry.descriptor(forBundleID: bundleID),
                  descriptor.trustTier == .dedicated
            else {
                return nil
            }
            return descriptor.app
        }
        if let app = preferredApp(from: dedicated) {
            return app
        }

        let chat = inputHolders.compactMap { process -> MeetingApp? in
            guard outputPIDs.contains(process.pid),
                  let bundleID = process.bundleID,
                  let descriptor = MeetingAppRegistry.descriptor(forBundleID: bundleID),
                  descriptor.trustTier == .chat
            else {
                return nil
            }
            return descriptor.app
        }
        if let app = preferredApp(from: chat) {
            return app
        }

        let browser = inputHolders.compactMap { process -> MeetingApp? in
            guard let bundleID = process.bundleID,
                  let descriptor = MeetingAppRegistry.descriptor(forBundleID: bundleID),
                  descriptor.trustTier == .browser
            else {
                return nil
            }
            let isFrontmost = signal.frontmostBundleID == bundleID
            let urlMatchesAudioBrowser = signal.recognizedMeetingURLBundleIDs.contains(bundleID)
            // Default: require a recognized meeting URL. Frontmost-alone is
            // only accepted in the legacy (config-relaxed) path.
            let qualifies = config.browserRequiresMeetingURL
                ? urlMatchesAudioBrowser
                : (isFrontmost || urlMatchesAudioBrowser)
            return qualifies ? descriptor.app : nil
        }
        return browser.first
    }

    private static func preferredApp(from apps: [MeetingApp]) -> MeetingApp? {
        MeetingApp.allCases.first { preferred in
            apps.contains(preferred)
        }
    }
}
