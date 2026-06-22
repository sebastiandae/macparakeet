import Foundation

/// Pure auto-stop policy for ADR-023. No AppKit, timers, audio APIs, or UI.
/// The app coordinator owns signal observation, grace clocks, and countdown UI;
/// this policy only decides whether the current observation is stop-eligible.
public enum MeetingAutoStopPolicy {
    public struct MeetingContext: Sendable, Equatable {
        /// Recognized meeting apps observed running at or after recording start.
        public var observedMeetingAppBundleIDs: Set<String>
        /// Dedicated meeting apps (Zoom/Teams/Webex/FaceTime) that have held an
        /// audio session during this recording. Seeded/augmented by the
        /// coordinator after an acquisition dwell; once present, an entry stays
        /// until the user vetoes an audio-ended stop for it (ADR-023 Phase C).
        public var meetingAudioOwnerBundleIDs: Set<String>
        public var startedAt: Date

        public init(
            observedMeetingAppBundleIDs: Set<String>,
            startedAt: Date,
            meetingAudioOwnerBundleIDs: Set<String> = []
        ) {
            self.observedMeetingAppBundleIDs = observedMeetingAppBundleIDs
            self.meetingAudioOwnerBundleIDs = meetingAudioOwnerBundleIDs
            self.startedAt = startedAt
        }
    }

    public struct Observation: Sendable, Equatable {
        public var now: Date
        public var isRecording: Bool
        public var isPaused: Bool
        public var runningMeetingAppBundleIDs: Set<String>
        /// Dedicated meeting apps currently holding input OR output audio.
        public var meetingAppsHoldingAudio: Set<String>
        /// Continuous seconds where both meeting channels have stayed below
        /// the coordinator's silence threshold.
        public var continuousSilenceSeconds: TimeInterval

        public init(
            now: Date,
            isRecording: Bool,
            isPaused: Bool,
            runningMeetingAppBundleIDs: Set<String>,
            continuousSilenceSeconds: TimeInterval,
            meetingAppsHoldingAudio: Set<String> = []
        ) {
            self.now = now
            self.isRecording = isRecording
            self.isPaused = isPaused
            self.runningMeetingAppBundleIDs = runningMeetingAppBundleIDs
            self.meetingAppsHoldingAudio = meetingAppsHoldingAudio
            self.continuousSilenceSeconds = continuousSilenceSeconds
        }
    }

    public struct Config: Sendable, Equatable {
        public var appQuitEnabled: Bool
        public var silenceEnabled: Bool
        /// ADR-023 Phase C: the dedicated meeting app that owned the call's audio
        /// session released it while the app stays open ("call ended").
        public var meetingAudioEndedEnabled: Bool
        /// Read by the app coordinator before it calls the policy for an
        /// app-quit proposal. Stored here so one config object describes the
        /// complete ADR-023 posture.
        public var appQuitGraceSeconds: TimeInterval
        public var silenceGraceSeconds: TimeInterval
        public var meetingAudioEndedGraceSeconds: TimeInterval

        public init(
            appQuitEnabled: Bool = true,
            silenceEnabled: Bool = true,
            meetingAudioEndedEnabled: Bool = true,
            appQuitGraceSeconds: TimeInterval = 15,
            silenceGraceSeconds: TimeInterval = 240,
            meetingAudioEndedGraceSeconds: TimeInterval = 3
        ) {
            self.appQuitEnabled = appQuitEnabled
            self.silenceEnabled = silenceEnabled
            self.meetingAudioEndedEnabled = meetingAudioEndedEnabled
            self.appQuitGraceSeconds = appQuitGraceSeconds
            self.silenceGraceSeconds = silenceGraceSeconds
            self.meetingAudioEndedGraceSeconds = meetingAudioEndedGraceSeconds
        }

        public static let `default` = Config()
    }

    public enum StopReason: Sendable, Equatable, Hashable {
        case meetingAppClosed(bundleID: String)
        case prolongedSilence
        /// Payload-less so it is a stable grace-clock / telemetry key; the
        /// coordinator scopes the "keep recording" veto per bundle ID.
        case meetingAudioEnded

        public var telemetryReason: TelemetryMeetingAutoStopReason {
            switch self {
            case .meetingAppClosed:
                return .meetingAppClosed
            case .prolongedSilence:
                return .prolongedSilence
            case .meetingAudioEnded:
                return .meetingAudioEnded
            }
        }
    }

    public enum Decision: Sendable, Equatable {
        case keepRecording
        case proposeStop(reason: StopReason)
    }

    public static func evaluate(
        context: MeetingContext,
        observation: Observation,
        config: Config
    ) -> Decision {
        guard observation.isRecording, !observation.isPaused else {
            return .keepRecording
        }

        if config.appQuitEnabled,
           let closedBundleID = closedObservedMeetingApp(
               observed: context.observedMeetingAppBundleIDs,
               running: observation.runningMeetingAppBundleIDs
           ) {
            return .proposeStop(reason: .meetingAppClosed(bundleID: closedBundleID))
        }

        // Phase C: every dedicated app that owned the call's audio has released
        // it. Intentionally independent of whether the app still runs, so it
        // also backstops a missed/disabled app-quit. App-quit is checked first
        // above, so a quitting app yields `.meetingAppClosed`, not this.
        if config.meetingAudioEndedEnabled,
           !context.meetingAudioOwnerBundleIDs.isEmpty,
           context.meetingAudioOwnerBundleIDs.isDisjoint(with: observation.meetingAppsHoldingAudio) {
            return .proposeStop(reason: .meetingAudioEnded)
        }

        if config.silenceEnabled,
           observation.continuousSilenceSeconds >= config.silenceGraceSeconds {
            return .proposeStop(reason: .prolongedSilence)
        }

        return .keepRecording
    }

    private static func closedObservedMeetingApp(
        observed: Set<String>,
        running: Set<String>
    ) -> String? {
        observed
            .subtracting(running)
            .sorted()
            .first
    }
}
