import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct VokelControlsBundle: WidgetBundle {
    var body: some Widget {
        VokelDictateControl()
        VokelKeyboardStandbyControl()
        VokelKeyboardLiveActivity()
    }
}

struct VokelDictateControl: ControlWidget {
    static let kind = "ca.gth.vokel.controls.dictate"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: OpenVokelDictationIntent()) {
                Label {
                    Text("control.dictate.title")
                } icon: {
                    Image(systemName: "waveform")
                }
            }
        }
        .displayName("control.dictate.display_name")
        .description("control.dictate.description")
    }
}

/// System-wide Control Center / Action Button / Lock Screen control that arms or disarms
/// VokelKeyboard strictly in the background without leaving the user's current app.
struct VokelKeyboardStandbyControl: ControlWidget {
    static let kind = "ca.gth.vokel.controls.keyboard"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: ToggleKeyboardStandbyIntent()) {
                Label {
                    Text("control.keyboard.title")
                } icon: {
                    Image(systemName: "keyboard.badge.ellipsis")
                }
            }
        }
        .displayName("control.keyboard.display_name")
        .description("control.keyboard.description")
    }
}

/// Dynamic Island and Lock Screen Live Activity displaying active VokelKeyboard standby state,
/// language pair, live countdown timer, and a 1-tap background Stop button.
struct VokelKeyboardLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: VokelKeyboardActivityAttributes.self) { context in
            lockScreenBanner(state: context.state, sessionID: context.attributes.sessionID)
                .activityBackgroundTint(DesignTokens.Colors.background)
                .activitySystemActionForegroundColor(DesignTokens.Colors.accent)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        Image(systemName: context.state.isRecording ? "waveform" : "keyboard.badge.ellipsis")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(context.state.isRecording ? DesignTokens.Colors.recordingText : DesignTokens.Colors.accent)
                        Text("Vokel")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(DesignTokens.Colors.inkPrimary)
                    }
                    .padding(.leading, DesignTokens.Spacing.xs)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.state.languageBadge)
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.accentTeal)
                        .padding(.horizontal, DesignTokens.Spacing.sm)
                        .padding(.vertical, DesignTokens.Spacing.xs)
                        .background(DesignTokens.Colors.surfaceSecondary, in: Capsule())
                }

                DynamicIslandExpandedRegion(.bottom) {
                    HStack(spacing: DesignTokens.Spacing.md) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(context.state.isRecording
                                 ? LocalizedStringKey("live.keyboard.recording")
                                 : LocalizedStringKey("live.keyboard.ready"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(context.state.isRecording ? DesignTokens.Colors.recordingText : DesignTokens.Colors.inkPrimary)
                            countdownView(until: context.state.armedUntil, isRecording: context.state.isRecording)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(DesignTokens.Colors.inkSecondary)
                        }
                        Spacer(minLength: 0)
                        Button(intent: StopKeyboardStandbyIntent(sessionID: context.attributes.sessionID)) {
                            Label {
                                Text("control.keyboard.stop_short")
                            } icon: {
                                Image(systemName: "power")
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(DesignTokens.Colors.inkPrimary)
                            .padding(.horizontal, DesignTokens.Spacing.md)
                            .padding(.vertical, DesignTokens.Spacing.xs)
                            .background(DesignTokens.Colors.surfaceSecondary, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, DesignTokens.Spacing.xs)
                }
            } compactLeading: {
                Image(systemName: context.state.isRecording ? "waveform" : "mic.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(context.state.isRecording ? DesignTokens.Colors.recordingText : DesignTokens.Colors.accent)
            } compactTrailing: {
                countdownView(until: context.state.armedUntil, isRecording: context.state.isRecording)
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(context.state.isRecording ? DesignTokens.Colors.recordingText : DesignTokens.Colors.accent)
                    .frame(maxWidth: 44, alignment: .trailing)
            } minimal: {
                Image(systemName: context.state.isRecording ? "waveform" : "mic.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(context.state.isRecording ? DesignTokens.Colors.recordingText : DesignTokens.Colors.accent)
            }
            .keylineTint(context.state.isRecording ? DesignTokens.Colors.recordingText : DesignTokens.Colors.accent)
        }
    }

    @ViewBuilder
    private func lockScreenBanner(state: VokelKeyboardActivityAttributes.ContentState, sessionID: String) -> some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            ZStack {
                Circle()
                    .fill((state.isRecording ? DesignTokens.Colors.recording : DesignTokens.Colors.accent).opacity(0.18))
                    .frame(width: 36, height: 36)
                Image(systemName: state.isRecording ? "waveform" : "keyboard.badge.ellipsis")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(state.isRecording ? DesignTokens.Colors.recordingText : DesignTokens.Colors.accent)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Text(state.isRecording
                         ? LocalizedStringKey("live.keyboard.recording")
                         : LocalizedStringKey("live.keyboard.ready"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.inkPrimary)
                    Text(state.languageBadge)
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.accentTeal)
                }
                countdownView(until: state.armedUntil, isRecording: state.isRecording)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
            }

            Spacer(minLength: 0)

            Button(intent: StopKeyboardStandbyIntent(sessionID: sessionID)) {
                Image(systemName: "power")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.inkPrimary)
                    .frame(width: 36, height: 36)
                    .background(DesignTokens.Colors.surfaceSecondary, in: Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, DesignTokens.Spacing.md)
    }

    @ViewBuilder
    private func countdownView(until deadline: Date, isRecording: Bool) -> some View {
        let now = Date()
        if isRecording {
            Text("REC")
        } else if deadline > now {
            Text(timerInterval: now...deadline, countsDown: true)
        } else {
            Text("0:00")
        }
    }
}
