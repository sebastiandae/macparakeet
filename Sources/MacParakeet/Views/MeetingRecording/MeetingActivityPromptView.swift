import SwiftUI

/// Drives the prompt's bottom countdown bar. The controller advances
/// `remainingFraction` from 1 → 0 over the auto-dismiss window and pauses it
/// while the pointer is over the card, so the bar freezes on hover.
@MainActor
@Observable
final class MeetingActivityPromptCountdown {
    /// 1 = full time remaining, 0 = elapsed. Bar width binds to this.
    var remainingFraction: Double = 1
}

/// "Record this meeting?" prompt (ADR-024 Phase C). A small, dismissible card
/// shown top-right when activity detection recognizes a live meeting in
/// `.prompt` mode. It mirrors the countdown toast's visual language (rosette +
/// meeting-pill palette) and carries an auto-dismiss countdown bar along the
/// bottom — when it runs out the prompt closes itself (treated as "Not now").
/// Hovering the card pauses the countdown. `.return` = Record, `.escape` /
/// close-X = Not now.
struct MeetingActivityPromptView: View {
    /// Human-readable label for the detected meeting (e.g. "Zoom"), or nil for
    /// a generic camera-only detection.
    let appLabel: String?
    /// Affirmative action — start recording. Bound to `.return`.
    let onRecord: () -> Void
    /// Dismissive action — Not now. Bound to `.escape`, the close-X, and the
    /// countdown running out.
    let onDecline: () -> Void
    /// Bottom-bar progress, advanced (and paused on hover) by the controller.
    let countdown: MeetingActivityPromptCountdown

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var subtitle: String {
        if let appLabel {
            return "\(appLabel) looks active"
        }
        return "A meeting looks active"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: DesignSystem.Spacing.md) {
                MerkabaPillIcon(
                    isAnimating: !reduceMotion,
                    audioLevel: 0,
                    showStem: false
                )
                .frame(width: 30, height: 30)
                .frame(width: 46, height: 46)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Record this meeting?")
                        .font(DesignSystem.Typography.meetingPillStatus)
                        .foregroundStyle(DesignSystem.Colors.meetingPillText)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(DesignSystem.Colors.meetingPillText.opacity(0.6))
                        .lineLimit(1)
                }

                Spacer(minLength: DesignSystem.Spacing.sm)

                recordButton
            }
            .padding(.horizontal, DesignSystem.Spacing.md)
            .padding(.vertical, DesignSystem.Spacing.sm + 2)
        }
        .frame(width: 360)
        .background(card)
        .overlay(alignment: .topLeading) { closeButton }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("Record this meeting? \(subtitle)"))
    }

    /// Coral primary, drawn as a plain button over a self-filled capsule so it
    /// stays fully vivid even though the host panel is non-key (standard
    /// `.bordered`/tinted buttons dim in an inactive window — the whole reason
    /// this is hand-styled).
    private var recordButton: some View {
        Button(action: onRecord) {
            Text("Record")
                .font(DesignSystem.Typography.caption.weight(.semibold))
                .foregroundStyle(.white)
                .fixedSize()
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Capsule().fill(DesignSystem.Colors.accent))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.return, modifiers: [])
        .accessibilityLabel("Record this meeting")
    }

    /// Close affordance in the top-left corner (sits in the rosette frame's
    /// empty corner). The sole dismiss control now that "Not now" is gone —
    /// also carries the `.escape` shortcut.
    private var closeButton: some View {
        Button(action: onDecline) {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(DesignSystem.Colors.meetingPillText.opacity(0.7))
                .frame(width: 18, height: 18)
                .background(Circle().fill(DesignSystem.Colors.meetingPillText.opacity(0.12)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.escape, modifiers: [])
        .padding(6)
        .accessibilityLabel("Dismiss")
    }

    private var card: some View {
        RoundedRectangle(cornerRadius: DesignSystem.Layout.cardCornerRadius)
            .fill(DesignSystem.Colors.meetingPillBackground)
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.Layout.cardCornerRadius)
                    .stroke(DesignSystem.Colors.meetingPillStroke, lineWidth: 0.5)
            )
            .overlay(alignment: .bottom) { countdownBar }
            .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Layout.cardCornerRadius))
            .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
    }

    /// Thin depleting bar along the card's bottom edge — the visible timer,
    /// paused while hovered.
    private var countdownBar: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(DesignSystem.Colors.meetingPillText.opacity(0.10))
                Rectangle()
                    .fill(DesignSystem.Colors.accent)
                    .frame(width: max(0, geo.size.width * countdown.remainingFraction))
            }
        }
        .frame(height: 3)
        .accessibilityHidden(true)
    }
}
