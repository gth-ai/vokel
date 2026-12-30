import SwiftUI

/// Precision flat acoustic waveform aligned with Acadie Intelligent Brand Kit V2:
/// crisp single-tone vertical bars (zero Amber-to-Teal gradients), monospaced tabular timer.
struct WaveformView: View {
    let phase: DictationPhase
    let levels: [Float]
    let elapsed: TimeInterval
    var showsElapsedLabel: Bool = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let barCount = 7
    private let idlePattern: [CGFloat] = [0.22, 0.36, 0.50, 0.62, 0.50, 0.36, 0.22]

    var body: some View {
        VStack(spacing: DesignTokens.Spacing.sm) {
            Group {
                switch phase {
                case .recording:
                    recordingBars
                case .starting, .stopping, .transcribing, .loadingModel:
                    processingBars
                case .idle, .error:
                    idleBars
                }
            }
            .frame(height: 32)
            .accessibilityHidden(true)

            if phase == .recording && showsElapsedLabel {
                Text(formattedElapsed(elapsed))
                    .font(.footnote.monospacedDigit().weight(.medium))
                    .fontDesign(.monospaced)
                    .foregroundStyle(DesignTokens.Colors.recordingText)
                    .accessibilityLabel(L10n.tr("waveform.a11y.duration", formattedElapsed(elapsed)))
            }
        }
    }

    private var recordingBars: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            ForEach(0..<barCount, id: \.self) { index in
                let level = index < levels.count ? CGFloat(levels[index]) : 0.12
                let height = reduceMotion ? 16 : max(6, min(30, 6 + level * 24))
                Capsule(style: .continuous)
                    .fill(DesignTokens.Colors.recordingText)
                    .frame(width: 4, height: height)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: levels)
    }

    private var processingBars: some View {
        TimelineView(.periodic(from: .now, by: reduceMotion ? 2.0 : 0.24)) { timeline in
            let step = reduceMotion ? 3 : Int(timeline.date.timeIntervalSinceReferenceDate / 0.24) % barCount
            HStack(spacing: DesignTokens.Spacing.sm) {
                ForEach(0..<barCount, id: \.self) { idx in
                    let active = idx == step || idx == (step + 1) % barCount
                    Capsule(style: .continuous)
                        .fill(active ? DesignTokens.Colors.accentTeal : DesignTokens.Colors.border)
                        .frame(width: 4, height: active ? 22 : 8)
                }
            }
        }
    }

    private var idleBars: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            ForEach(0..<barCount, id: \.self) { idx in
                Capsule(style: .continuous)
                    .fill(DesignTokens.Colors.accent.opacity(DesignTokens.Opacity.idleWaveform))
                    .frame(width: 4, height: max(6, idlePattern[idx] * 24))
            }
        }
    }

    private func formattedElapsed(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}
