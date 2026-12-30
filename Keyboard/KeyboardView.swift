import SwiftUI
import UIKit

enum KeyboardL10n {
    private static let bundle = Bundle(for: KeyboardViewController.self)

    static func tr(_ key: String) -> String {
        NSLocalizedString(key, tableName: nil, bundle: bundle, value: key, comment: "")
    }

    static func tr(_ key: String, _ args: CVarArg...) -> String {
        let format = NSLocalizedString(key, tableName: nil, bundle: bundle, value: key, comment: "")
        return String(format: format, locale: Locale.current, arguments: args)
    }
}

/// Vokel dark-first SwiftUI voice keyboard for system-wide offline dictation in any app.
/// Uses an always-mounted mic control across `.armed`/`.starting`/`.recording` with `@GestureState`
/// so both quick-tap (hands-free) and press-and-hold (walkie-talkie) work deterministically without unmounting.
struct VokelKeyboardView: View {
    @Bindable var client: KeyboardBridgeClient
    @Bindable var documentState: KeyboardDocumentState

    let onOpenHostAppToArm: () -> Void
    let onNextKeyboard: () -> Void
    let onInsertSavedLast: () -> Void
    let onUndoInsertion: () -> Void
    let onSpace: () -> Void
    let onBackspaceTap: () -> Void
    let onBackspaceHoldStart: () -> Void
    let onBackspaceHoldEnd: () -> Void
    let onReturn: () -> Void
    let onStartDictation: () -> Void
    let onStopDictation: () -> Void
    let onCancelDictation: () -> Void
    let onDisarm: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @GestureState private var micPressed = false
    @GestureState private var backspacePressed = false
    @State private var micPressStartDate: Date?
    @State private var recordingStartedAt: Date?
    @State private var isHoldToTalkEngaged = false
    @State private var autoScrollToBottom = true

    private let spokenCodes: [(code: String, short: String, name: String)] = [
        ("auto", "AUTO", "Auto FR/EN"),
        ("fr", "FR", "Français"),
        ("en", "EN", "English"),
        ("es", "ES", "Español"),
        ("de", "DE", "Deutsch"),
        ("it", "IT", "Italiano"),
        ("pt", "PT", "Português")
    ]

    private let allTargetCodes: [(code: String, short: String, name: String)] = [
        ("off", "OFF", KeyboardL10n.tr("kb.translate.off")),
        ("en", "EN", "English"),
        ("fr", "FR", "Français"),
        ("es", "ES", "Español"),
        ("de", "DE", "Deutsch"),
        ("it", "IT", "Italiano"),
        ("pt", "PT", "Português")
    ]

    private var availableTargetCodes: [(code: String, short: String, name: String)] {
        if client.languageCode == "auto" {
            return allTargetCodes
        }
        return allTargetCodes.filter { $0.code == "off" || $0.code != client.languageCode }
    }

    private var isWarmSession: Bool {
        switch client.connectionState {
        case .armed, .starting, .recording, .transcribing: return true
        case .checking, .cold, .needsFullAccess: return false
        }
    }

    private var isActivelyRecording: Bool {
        client.connectionState == .recording || client.connectionState == .starting
    }

    private var effectiveTranslationActive: Bool {
        guard client.translationTargetCode != "off" else { return false }
        if client.languageCode == "auto", let det = client.detectedLanguage, det.lowercased() == client.translationTargetCode.lowercased() {
            return false
        }
        return client.languageCode.lowercased() != client.translationTargetCode.lowercased()
    }

    var body: some View {
        ZStack {
            DesignTokens.Colors.background.ignoresSafeArea()

            if documentState.isSecureField {
                secureFieldGuardView
            } else {
                VStack(spacing: DesignTokens.Spacing.xs) {
                    topControlsStrip
                    centerContentArea
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    bottomUtilityRow
                }
                .padding(.horizontal, DesignTokens.Spacing.md)
                .padding(.vertical, DesignTokens.Spacing.xs)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: micPressed) { _, down in
            handleMicPressChanged(isDown: down)
        }
        .onChange(of: backspacePressed) { _, down in
            if down {
                onBackspaceTap()
                onBackspaceHoldStart()
            } else {
                onBackspaceHoldEnd()
            }
        }
        .onChange(of: client.connectionState) { _, newState in
            if newState == .recording {
                autoScrollToBottom = true
                if recordingStartedAt == nil {
                    recordingStartedAt = Date()
                }
            } else if newState == .cold || newState == .needsFullAccess {
                recordingStartedAt = nil
                isHoldToTalkEngaged = false
            } else if newState == .armed && !micPressed {
                recordingStartedAt = nil
                isHoldToTalkEngaged = false
            }
        }
    }

    // MARK: - Unified Tap + Hold-to-Talk Gesture State Machine

    private func handleMicPressChanged(isDown: Bool) {
        if isDown {
            guard client.connectionState != .transcribing else { return }
            micPressStartDate = Date()

            if client.connectionState == .armed {
                isHoldToTalkEngaged = true
                recordingStartedAt = Date()
                onStartDictation()
            } else if client.connectionState == .recording {
                // Ignore accidental double-tap bounce within 300 ms of starting hands-free dictation.
                let sinceStart = recordingStartedAt.map { Date().timeIntervalSince($0) } ?? 1.0
                if sinceStart >= 0.30 {
                    isHoldToTalkEngaged = false
                    onStopDictation()
                }
            }
        } else {
            let heldSeconds = micPressStartDate.map { Date().timeIntervalSince($0) } ?? 0
            micPressStartDate = nil
            let shouldFinishHold = isHoldToTalkEngaged
                && heldSeconds >= 0.45
                && (client.connectionState == .starting || client.connectionState == .recording)
            isHoldToTalkEngaged = false
            if shouldFinishHold {
                onStopDictation()
            }
        }
    }

    private func handleMicAccessibilityTap() {
        if client.connectionState == .armed {
            recordingStartedAt = Date()
            onStartDictation()
        } else if isActivelyRecording {
            onStopDictation()
        }
    }

    // MARK: - Secure / Password Field Guard

    private var secureFieldGuardView: some View {
        VStack(spacing: DesignTokens.Spacing.md) {
            Image(systemName: "lock.shield.fill")
                .font(.title2)
                .foregroundStyle(DesignTokens.Colors.accentTeal)
            Text(KeyboardL10n.tr("kb.secure.message"))
                .font(.footnote.weight(.medium))
                .foregroundStyle(DesignTokens.Colors.inkSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, DesignTokens.Spacing.lg)

            Button {
                onNextKeyboard()
            } label: {
                Label(KeyboardL10n.tr("kb.secure.switch_keyboard"), systemImage: "globe")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.accentOnSolid)
                    .padding(.horizontal, DesignTokens.Spacing.lg)
                    .frame(minHeight: DesignTokens.Target.touch)
            }
            .buttonStyle(.borderedProminent)
            .tint(DesignTokens.Colors.accent)
        }
        .padding(DesignTokens.Spacing.lg)
    }

    // MARK: - Top Controls Strip (44 pt touch targets around compact Brand Kit V2 pills)

    private var topControlsStrip: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Menu {
                ForEach(spokenCodes, id: \.code) { item in
                    Button {
                        Task { await client.updateLanguage(item.code) }
                    } label: {
                        if client.languageCode == item.code {
                            Label(item.name, systemImage: "checkmark")
                        } else {
                            Text(item.name)
                        }
                    }
                }
            } label: {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Image(systemName: "waveform")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.accent)
                    Text(spokenShortLabel)
                        .font(.caption.weight(.semibold))
                        .fontDesign(.monospaced)
                        .lineLimit(1)
                }
                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                .padding(.horizontal, DesignTokens.Spacing.sm)
                .frame(minHeight: DesignTokens.Keyboard.pillVisualHeight)
                .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.small, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.small, style: .continuous)
                        .stroke(DesignTokens.Colors.border, lineWidth: 1)
                )
                .frame(minHeight: DesignTokens.Target.touch)
                .contentShape(Rectangle())
            }
            .disabled(isActivelyRecording || client.connectionState == .transcribing)
            .accessibilityLabel(KeyboardL10n.tr("kb.a11y.spoken_language", spokenDisplayName))

            Menu {
                ForEach(availableTargetCodes, id: \.code) { item in
                    Button {
                        Task { await client.updateTranslationTarget(item.code) }
                    } label: {
                        if client.translationTargetCode == item.code {
                            Label(item.name, systemImage: "checkmark")
                        } else {
                            Text(item.name)
                        }
                    }
                }
            } label: {
                let isTranslating = effectiveTranslationActive
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Image(systemName: "translate")
                        .font(.caption2.weight(.semibold))
                    Text(translationPillLabel)
                        .font(.caption.weight(.semibold))
                        .fontDesign(.monospaced)
                        .lineLimit(1)
                }
                .foregroundStyle(isTranslating ? DesignTokens.Colors.accentTeal : DesignTokens.Colors.inkSecondary)
                .padding(.horizontal, DesignTokens.Spacing.sm)
                .frame(minHeight: DesignTokens.Keyboard.pillVisualHeight)
                .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.small, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.small, style: .continuous)
                        .stroke(
                            isTranslating
                                ? DesignTokens.Colors.accentTeal.opacity(DesignTokens.Opacity.borderAccent)
                                : DesignTokens.Colors.border,
                            lineWidth: 1
                        )
                )
                .frame(minHeight: DesignTokens.Target.touch)
                .contentShape(Rectangle())
            }
            .disabled(isActivelyRecording || client.connectionState == .transcribing)
            .accessibilityLabel(KeyboardL10n.tr("kb.a11y.target_language", targetDisplayName))

            Spacer(minLength: 0)

            statusBadge

            if client.connectionState == .armed {
                Button {
                    onDisarm()
                } label: {
                    Image(systemName: "power")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.inkSecondary)
                        .frame(width: DesignTokens.Keyboard.pillVisualHeight, height: DesignTokens.Keyboard.pillVisualHeight)
                        .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.small, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.small, style: .continuous)
                                .stroke(DesignTokens.Colors.border, lineWidth: 1)
                        )
                        .frame(width: DesignTokens.Target.touch, height: DesignTokens.Target.touch)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(KeyboardL10n.tr("kb.a11y.disarm"))
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    private var spokenShortLabel: String {
        if client.languageCode == "auto", let detected = client.detectedLanguage, isActivelyRecording {
            return "AUTO·\(detected.uppercased())"
        }
        return spokenCodes.first(where: { $0.code == client.languageCode })?.short ?? client.languageCode.uppercased()
    }

    private var spokenDisplayName: String {
        spokenCodes.first(where: { $0.code == client.languageCode })?.name ?? client.languageCode.uppercased()
    }

    private var targetDisplayName: String {
        allTargetCodes.first(where: { $0.code == client.translationTargetCode })?.name ?? client.translationTargetCode.uppercased()
    }

    private var translationPillLabel: String {
        if effectiveTranslationActive {
            return "→ \(client.translationTargetCode.uppercased())"
        }
        return KeyboardL10n.tr("kb.translate.short")
    }

    private var statusBadge: some View {
        let info = statusMeta
        return HStack(spacing: DesignTokens.Spacing.xs) {
            if info.showDot {
                Circle()
                    .fill(info.color)
                    .frame(width: 6, height: 6)
            }
            Text(info.label)
                .font(.caption2.weight(.semibold))
                .fontDesign(.monospaced)
                .monospacedDigit()
                .foregroundStyle(info.color)
                .lineLimit(1)
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .frame(minHeight: DesignTokens.Keyboard.pillVisualHeight)
        .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.small, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.small, style: .continuous)
                .stroke(DesignTokens.Colors.border, lineWidth: 1)
        )
    }

    private var statusMeta: (label: String, color: Color, showDot: Bool) {
        switch client.connectionState {
        case .recording:
            let mins = max(0, client.recordingElapsedSeconds) / 60
            let secs = max(0, client.recordingElapsedSeconds) % 60
            return (String(format: "%02d:%02d", mins, secs), DesignTokens.Colors.recordingText, true)
        case .starting:
            return (KeyboardL10n.tr("kb.status.starting"), DesignTokens.Colors.accent, true)
        case .transcribing:
            return (KeyboardL10n.tr("kb.status.finishing"), DesignTokens.Colors.accentTeal, true)
        case .armed:
            let m = max(0, client.remainingStandbySeconds) / 60
            let s = max(0, client.remainingStandbySeconds) % 60
            return (String(format: "%@ %d:%02d", KeyboardL10n.tr("kb.status.ready"), m, s), DesignTokens.Colors.success, true)
        case .needsFullAccess:
            return (KeyboardL10n.tr("kb.status.access"), DesignTokens.Colors.warning, true)
        case .checking:
            return (KeyboardL10n.tr("kb.status.connecting"), DesignTokens.Colors.inkSecondary, false)
        case .cold:
            return (KeyboardL10n.tr("kb.status.standby"), DesignTokens.Colors.inkSecondary, false)
        }
    }

    // MARK: - Center Content Area (Cold vs Warm Always-Mounted Voice Studio)

    @ViewBuilder
    private var centerContentArea: some View {
        if isWarmSession {
            if documentState.isLandscape {
                HStack(spacing: DesignTokens.Spacing.md) {
                    warmPreviewCard
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    persistentVoiceActionBar(compact: true)
                }
            } else {
                VStack(spacing: DesignTokens.Spacing.sm) {
                    warmPreviewCard
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    persistentVoiceActionBar(compact: false)
                }
            }
        } else {
            coldOrSetupArea
        }
    }

    /// 4-line auto-scrolling live preview when recording, or crisp feedback/quick-insert panel when armed.
    private var warmPreviewCard: some View {
        ZStack(alignment: .bottomTrailing) {
            if isActivelyRecording {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 0) {
                            if client.committedText.isEmpty && client.partialText.isEmpty && client.liveText.isEmpty {
                                Text(KeyboardL10n.tr("kb.recording.listening"))
                                    .font(.subheadline)
                                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
                            } else {
                                liveTranscriptAttributedText
                                    .font(.subheadline)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            Color.clear
                                .frame(height: 1)
                                .id("kbPreviewBottom")
                        }
                        .padding(.horizontal, DesignTokens.Spacing.md)
                        .padding(.vertical, DesignTokens.Spacing.sm)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .defaultScrollAnchor(.bottom)
                    .scrollIndicators(.hidden)
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 6).onChanged { _ in
                            autoScrollToBottom = false
                        }
                    )
                    .onChange(of: client.liveText, initial: true) { _, _ in
                        if autoScrollToBottom {
                            proxy.scrollTo("kbPreviewBottom", anchor: .bottom)
                        }
                    }

                    if !autoScrollToBottom {
                        Button {
                            autoScrollToBottom = true
                            proxy.scrollTo("kbPreviewBottom", anchor: .bottom)
                        } label: {
                            Label(KeyboardL10n.tr("kb.preview.back_to_live"), systemImage: "arrow.down")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(DesignTokens.Colors.accentTealOnSolid)
                                .padding(.horizontal, DesignTokens.Spacing.sm)
                                .frame(minHeight: 28)
                                .background(DesignTokens.Colors.accentTeal, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .padding(DesignTokens.Spacing.xs)
                    }
                }
            } else if client.connectionState == .transcribing {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    ProgressView()
                        .tint(DesignTokens.Colors.accentTeal)
                    Text(KeyboardL10n.tr("kb.transcribing.label"))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(DesignTokens.Colors.inkPrimary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, DesignTokens.Spacing.md)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // Armed idle card: shows error/notice or hint + optional 1-tap "Insert last dictation"
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    if let err = client.errorMessage, !err.isEmpty {
                        HStack(alignment: .top, spacing: DesignTokens.Spacing.xs) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(DesignTokens.Colors.recordingText)
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(DesignTokens.Colors.recordingText)
                                .lineLimit(2)
                        }
                    } else if let notice = client.noticeMessage, !notice.isEmpty {
                        HStack(alignment: .top, spacing: DesignTokens.Spacing.xs) {
                            Image(systemName: "info.circle.fill")
                                .font(.caption)
                                .foregroundStyle(DesignTokens.Colors.accentTeal)
                            Text(notice)
                                .font(.caption)
                                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                                .lineLimit(2)
                        }
                    } else {
                        Text(KeyboardL10n.tr("kb.armed.hint"))
                            .font(.footnote)
                            .foregroundStyle(DesignTokens.Colors.inkSecondary)
                            .lineLimit(2)
                    }

                    if !client.validLastSavedText.isEmpty {
                        Button {
                            onInsertSavedLast()
                        } label: {
                            HStack(spacing: DesignTokens.Spacing.xs) {
                                Image(systemName: "text.insert")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(DesignTokens.Colors.accentTeal)
                                Text(KeyboardL10n.tr("kb.insert_last_button"))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(DesignTokens.Colors.inkPrimary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, DesignTokens.Spacing.sm)
                            .frame(minHeight: 32)
                            .background(DesignTokens.Colors.surfaceSecondary, in: Capsule())
                            .overlay(Capsule().stroke(DesignTokens.Colors.border, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, DesignTokens.Spacing.md)
                .padding(.vertical, DesignTokens.Spacing.sm)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .frame(minHeight: documentState.isLandscape ? 64 : DesignTokens.Keyboard.previewMinHeight)
        .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                .stroke(
                    client.connectionState == .transcribing
                        ? DesignTokens.Colors.accentTeal.opacity(DesignTokens.Opacity.borderAccent)
                        : DesignTokens.Colors.border,
                    lineWidth: 1
                )
        )
    }

    private var liveTranscriptAttributedText: Text {
        let committed = client.committedText
        let partial = client.partialText
        if committed.isEmpty && partial.isEmpty {
            return Text(client.liveText).foregroundStyle(DesignTokens.Colors.inkPrimary)
        }
        if committed.isEmpty {
            return Text(partial).foregroundStyle(DesignTokens.Colors.inkSecondary)
        }
        if partial.isEmpty {
            return Text(committed).foregroundStyle(DesignTokens.Colors.inkPrimary)
        }
        let stablePart = Text(committed).foregroundStyle(DesignTokens.Colors.inkPrimary)
        let provisionalPart = Text(" " + partial).foregroundStyle(DesignTokens.Colors.inkSecondary)
        return Text("\(stablePart)\(provisionalPart)")
    }

    /// Always-mounted primary Mic / Insert control bar: never unmounts when transitioning `.armed` -> `.recording`,
    /// guaranteeing `@GestureState` and hold-to-talk release fire cleanly on every single touch.
    private func persistentVoiceActionBar(compact: Bool) -> some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            if isActivelyRecording {
                Button {
                    onCancelDictation()
                } label: {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.inkPrimary)
                        .frame(width: DesignTokens.Target.touch, height: DesignTokens.Target.touch)
                        .background(DesignTokens.Colors.surface, in: Circle())
                        .overlay(Circle().stroke(DesignTokens.Colors.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(KeyboardL10n.tr("kb.a11y.cancel"))
            }

            if isActivelyRecording && !compact {
                keyboardWaveform
            }

            // Single persistent Mic / Insert control (never unmounted between armed, starting, and recording)
            HStack(spacing: DesignTokens.Spacing.sm) {
                if client.connectionState == .transcribing {
                    ProgressView()
                        .tint(DesignTokens.Colors.accentTeal)
                        .controlSize(.small)
                    Text(KeyboardL10n.tr("kb.status.finishing"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.inkPrimary)
                } else if isActivelyRecording {
                    Image(systemName: "stop.fill")
                        .font(.caption.weight(.bold))
                    Text(micPressed && isHoldToTalkEngaged
                         ? KeyboardL10n.tr("kb.recording.release_to_insert")
                         : KeyboardL10n.tr("kb.recording.insert"))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                } else {
                    Image(systemName: "mic.fill")
                        .font(.subheadline.weight(.semibold))
                    Text(KeyboardL10n.tr("kb.a11y.dictate"))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(
                client.connectionState == .transcribing
                    ? DesignTokens.Colors.inkPrimary
                    : (isActivelyRecording ? DesignTokens.Colors.recordingOnSolid : DesignTokens.Colors.accentOnSolid)
            )
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .frame(maxWidth: compact ? nil : .infinity, minHeight: DesignTokens.Target.touch)
            .background(
                client.connectionState == .transcribing
                    ? DesignTokens.Colors.surfaceSecondary
                    : (isActivelyRecording ? DesignTokens.Colors.recording : DesignTokens.Colors.accent),
                in: Capsule()
            )
            .scaleEffect(micPressed ? 0.97 : 1.0)
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($micPressed) { _, pressed, _ in
                        pressed = true
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(isActivelyRecording ? KeyboardL10n.tr("kb.recording.insert") : KeyboardL10n.tr("kb.a11y.dictate"))
            .accessibilityAction {
                handleMicAccessibilityTap()
            }
            .id("vokelPersistentMicControl")
        }
    }

    private var keyboardWaveform: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            ForEach(Array(client.levels.enumerated()), id: \.offset) { _, lvl in
                let clamped = CGFloat(min(max(lvl, 0.14), 1.0))
                let barHeight = reduceMotion ? 12 : (6 + clamped * (DesignTokens.Keyboard.waveformMaxHeight - 6))
                Capsule()
                    .fill(DesignTokens.Colors.accentTeal)
                    .frame(width: 3.5, height: barHeight)
            }
        }
        .frame(height: DesignTokens.Keyboard.waveformMaxHeight)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: client.levels)
        .accessibilityHidden(true)
    }

    // MARK: - Cold / Checking / Needs Full Access Area

    @ViewBuilder
    private var coldOrSetupArea: some View {
        switch client.connectionState {
        case .checking:
            HStack(spacing: DesignTokens.Spacing.sm) {
                ProgressView()
                    .tint(DesignTokens.Colors.accentTeal)
                Text(KeyboardL10n.tr("kb.checking.body"))
                    .font(.subheadline)
                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .needsFullAccess:
            if documentState.isLandscape {
                HStack(spacing: DesignTokens.Spacing.md) {
                    ScrollView(.vertical, showsIndicators: false) {
                        Text(KeyboardL10n.tr("kb.full_access.body"))
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Colors.inkSecondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity)
                    Button {
                        onOpenHostAppToArm()
                    } label: {
                        Label(KeyboardL10n.tr("kb.full_access.open_vokel"), systemImage: "arrow.up.forward.app")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(DesignTokens.Colors.accentOnSolid)
                            .padding(.horizontal, DesignTokens.Spacing.md)
                            .frame(minHeight: DesignTokens.Target.touch)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DesignTokens.Colors.accent)
                    .fixedSize()
                }
                .padding(.horizontal, DesignTokens.Spacing.xs)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: DesignTokens.Spacing.sm) {
                    ScrollView(.vertical, showsIndicators: false) {
                        Text(KeyboardL10n.tr("kb.full_access.body"))
                            .font(.footnote)
                            .foregroundStyle(DesignTokens.Colors.inkSecondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity)
                    }
                    Button {
                        onOpenHostAppToArm()
                    } label: {
                        Label(KeyboardL10n.tr("kb.full_access.open_vokel"), systemImage: "arrow.up.forward.app")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DesignTokens.Colors.accentOnSolid)
                            .padding(.horizontal, DesignTokens.Spacing.lg)
                            .frame(minHeight: DesignTokens.Target.touch)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DesignTokens.Colors.accent)
                }
                .padding(.horizontal, DesignTokens.Spacing.sm)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

        default:
            if documentState.isLandscape {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Button {
                        onOpenHostAppToArm()
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.xs) {
                            Image(systemName: "mic.fill")
                                .font(.footnote.weight(.semibold))
                            Text(KeyboardL10n.tr("kb.cold.activate"))
                                .font(.footnote.weight(.semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(DesignTokens.Colors.accentOnSolid)
                        .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DesignTokens.Colors.accent)

                    if documentState.openAppFailed {
                        Text(KeyboardL10n.tr("kb.cold.open_manual"))
                            .font(.caption2)
                            .foregroundStyle(DesignTokens.Colors.warning)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else if !client.validLastSavedText.isEmpty {
                        Button {
                            onInsertSavedLast()
                        } label: {
                            HStack(spacing: DesignTokens.Spacing.xs) {
                                Image(systemName: "text.insert")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(DesignTokens.Colors.accentTeal)
                                Text(KeyboardL10n.tr("kb.insert_last_button"))
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(DesignTokens.Colors.inkPrimary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, DesignTokens.Spacing.md)
                            .frame(minHeight: DesignTokens.Target.touch)
                            .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                                    .stroke(DesignTokens.Colors.border, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: DesignTokens.Spacing.sm) {
                    Button {
                        onOpenHostAppToArm()
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            Image(systemName: "mic.fill")
                                .font(.subheadline.weight(.semibold))
                            Text(KeyboardL10n.tr("kb.cold.activate"))
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(DesignTokens.Colors.accentOnSolid)
                        .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DesignTokens.Colors.accent)

                    if documentState.openAppFailed {
                        Text(KeyboardL10n.tr("kb.cold.open_manual"))
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Colors.warning)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                    } else if !client.validLastSavedText.isEmpty {
                        Button {
                            onInsertSavedLast()
                        } label: {
                            HStack(spacing: DesignTokens.Spacing.xs) {
                                Image(systemName: "text.insert")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(DesignTokens.Colors.accentTeal)
                                Text(KeyboardL10n.tr("kb.insert_last_button"))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(DesignTokens.Colors.inkPrimary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, DesignTokens.Spacing.md)
                            .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch)
                            .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                                    .stroke(DesignTokens.Colors.border, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text(KeyboardL10n.tr("kb.cold.hint"))
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Colors.inkSecondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: - Bottom Utility Bar (Zero Key Shift, Strict Brand Kit V2)

    private var bottomUtilityRow: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            if documentState.showsNextKeyboardButton {
                Button {
                    onNextKeyboard()
                } label: {
                    Image(systemName: "globe")
                        .font(.body.weight(.medium))
                        .foregroundStyle(DesignTokens.Colors.inkPrimary)
                        .frame(width: DesignTokens.Target.touch, height: DesignTokens.Target.touch)
                        .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                                .stroke(DesignTokens.Colors.border, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(KeyboardL10n.tr("kb.a11y.next_keyboard"))
            }

            // Always reserve Undo slot so Spacebar width never jumps after insertion.
            Button {
                onUndoInsertion()
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(documentState.canUndoInsertion ? DesignTokens.Colors.accent : DesignTokens.Colors.inkSecondary.opacity(0.4))
                    .frame(width: DesignTokens.Target.touch, height: DesignTokens.Target.touch)
                    .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                            .stroke(DesignTokens.Colors.border, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .disabled(!documentState.canUndoInsertion)
            .accessibilityLabel(KeyboardL10n.tr("kb.a11y.undo"))

            Button {
                onSpace()
            } label: {
                Text(KeyboardL10n.tr("kb.key.space"))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
                    .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch)
                    .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                            .stroke(DesignTokens.Colors.border, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)

            // Backspace with @GestureState + single cancellable repeat Task + VoiceOver action
            Image(systemName: "delete.left")
                .font(.body.weight(.medium))
                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                .frame(width: DesignTokens.Target.touch + 6, height: DesignTokens.Target.touch)
                .background(
                    backspacePressed ? DesignTokens.Colors.surfaceSecondary : DesignTokens.Colors.surface,
                    in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                        .stroke(DesignTokens.Colors.border, lineWidth: 1)
                )
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($backspacePressed) { _, pressed, _ in
                            pressed = true
                        }
                )
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(KeyboardL10n.tr("kb.a11y.backspace"))
                .accessibilityAction {
                    onBackspaceTap()
                }

            // Return uses secondary surface per DESIGN.md so solid Amber remains strictly reserved for Mic/Activate.
            Button {
                onReturn()
            } label: {
                Text(documentState.returnKeyTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.inkPrimary)
                    .lineLimit(1)
                    .padding(.horizontal, DesignTokens.Spacing.md)
                    .frame(minWidth: DesignTokens.Keyboard.returnMinWidth, minHeight: DesignTokens.Target.touch)
                    .background(DesignTokens.Colors.surfaceSecondary, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                            .stroke(DesignTokens.Colors.border, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
}
