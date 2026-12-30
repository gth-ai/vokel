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

/// Pure Acadie Intelligent Brand Kit V2 SwiftUI voice keyboard for system-wide offline dictation in any iOS app.
struct VokelKeyboardView: View {
    @Bindable var client: KeyboardBridgeClient
    let isSecureField: Bool
    let returnKeyTitle: String
    let canUndoInsertion: Bool
    let hasNextKeyboardButton: Bool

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

    @State private var micPressStartDate: Date?
    @State private var isHoldingMic = false
    @State private var isHoldingBackspace = false

    private let spokenCodes: [(code: String, short: String, name: String)] = [
        ("auto", "AUTO", "Auto FR/EN"),
        ("fr", "FR", "Français"),
        ("en", "EN", "English"),
        ("es", "ES", "Español"),
        ("de", "DE", "Deutsch"),
        ("it", "IT", "Italiano"),
        ("pt", "PT", "Português")
    ]

    private let targetCodes: [(code: String, short: String, name: String)] = [
        ("off", "OFF", KeyboardL10n.tr("kb.translate.off")),
        ("en", "EN", "English"),
        ("fr", "FR", "Français"),
        ("es", "ES", "Español"),
        ("de", "DE", "Deutsch"),
        ("it", "IT", "Italiano"),
        ("pt", "PT", "Português")
    ]

    var body: some View {
        ZStack {
            DesignTokens.Colors.background.ignoresSafeArea()

            if isSecureField {
                secureFieldGuardView
            } else {
                VStack(spacing: DesignTokens.Spacing.sm) {
                    topControlsStrip
                    centerVoiceArea
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    bottomUtilityRow
                }
                .padding(.horizontal, DesignTokens.Spacing.md)
                .padding(.top, DesignTokens.Spacing.sm)
                .padding(.bottom, DesignTokens.Spacing.sm)
            }
        }
        .frame(height: 244)
    }

    // MARK: - Secure / Password Field Protection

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

    // MARK: - Top Controls Strip (Language, Translation, Live Status & Power-Off)

    private var topControlsStrip: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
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
                    Image(systemName: "globe")
                        .font(.caption2.weight(.semibold))
                    Text(spokenShortLabel)
                        .font(.caption.weight(.semibold))
                        .fontDesign(.monospaced)
                }
                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                .padding(.horizontal, DesignTokens.Spacing.sm)
                .frame(minHeight: 32)
                .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.small, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.small, style: .continuous)
                        .stroke(DesignTokens.Colors.border, lineWidth: 1)
                )
            }
            .disabled(client.connectionState == .recording || client.connectionState == .transcribing)

            Menu {
                ForEach(targetCodes, id: \.code) { item in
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
                let isTranslating = client.translationTargetCode != "off"
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Image(systemName: "translate")
                        .font(.caption2.weight(.semibold))
                    Text(isTranslating ? "→ \(client.translationTargetCode.uppercased())" : KeyboardL10n.tr("kb.translate.short"))
                        .font(.caption.weight(.semibold))
                        .fontDesign(.monospaced)
                }
                .foregroundStyle(isTranslating ? DesignTokens.Colors.accentTeal : DesignTokens.Colors.inkSecondary)
                .padding(.horizontal, DesignTokens.Spacing.sm)
                .frame(minHeight: 32)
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
            }
            .disabled(client.connectionState == .recording || client.connectionState == .transcribing)

            Spacer(minLength: 0)

            statusBadge

            if client.connectionState == .armed {
                Button {
                    onDisarm()
                } label: {
                    Image(systemName: "power")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.inkSecondary)
                        .frame(width: 32, height: 32)
                        .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.small, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.small, style: .continuous)
                                .stroke(DesignTokens.Colors.border, lineWidth: 1)
                        )
                }
                .accessibilityLabel(KeyboardL10n.tr("kb.a11y.disarm"))
            }
        }
    }

    private var spokenShortLabel: String {
        if client.languageCode == "auto", let detected = client.detectedLanguage, client.connectionState == .recording {
            return "AUTO · \(detected.uppercased())"
        }
        return spokenCodes.first(where: { $0.code == client.languageCode })?.short ?? client.languageCode.uppercased()
    }

    private var statusBadge: some View {
        let info = statusMeta
        return HStack(spacing: DesignTokens.Spacing.xs) {
            Circle()
                .fill(info.color)
                .frame(width: 6, height: 6)
            Text(info.label)
                .font(.caption2.weight(.semibold))
                .fontDesign(.monospaced)
                .foregroundStyle(info.color)
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .frame(minHeight: 32)
        .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.small, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.small, style: .continuous)
                .stroke(DesignTokens.Colors.border, lineWidth: 1)
        )
    }

    private var statusMeta: (label: String, color: Color) {
        switch client.connectionState {
        case .recording:
            return (KeyboardL10n.tr("kb.status.live"), DesignTokens.Colors.recordingText)
        case .transcribing:
            return (KeyboardL10n.tr("kb.status.finishing"), DesignTokens.Colors.accentTeal)
        case .armed:
            let m = max(0, client.remainingStandbySeconds) / 60
            let s = max(0, client.remainingStandbySeconds) % 60
            return (String(format: "%@ %d:%02d", KeyboardL10n.tr("kb.status.ready"), m, s), DesignTokens.Colors.success)
        case .needsFullAccess:
            return (KeyboardL10n.tr("kb.status.access"), DesignTokens.Colors.warning)
        case .checking, .cold:
            return (KeyboardL10n.tr("kb.status.standby"), DesignTokens.Colors.inkSecondary)
        }
    }

    // MARK: - Center Voice Zone

    @ViewBuilder
    private var centerVoiceArea: some View {
        switch client.connectionState {
        case .needsFullAccess:
            VStack(spacing: DesignTokens.Spacing.sm) {
                Text(KeyboardL10n.tr("kb.full_access.body"))
                    .font(.footnote)
                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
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

        case .checking, .cold:
            VStack(spacing: DesignTokens.Spacing.sm) {
                Button {
                    onOpenHostAppToArm()
                } label: {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Image(systemName: "mic.fill")
                            .font(.headline)
                        Text(KeyboardL10n.tr("kb.cold.activate"))
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(DesignTokens.Colors.accentOnSolid)
                    .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Colors.accent)

                if !client.lastSavedText.isEmpty {
                    Button {
                        onInsertSavedLast()
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.xs) {
                            Image(systemName: "text.insert")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(DesignTokens.Colors.accentTeal)
                            Text(KeyboardL10n.tr("kb.cold.insert_last", String(client.lastSavedText.prefix(42))))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, DesignTokens.Spacing.md)
                        .frame(maxWidth: .infinity, minHeight: 36)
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
                }
            }
            .frame(maxWidth: .infinity)

        case .armed:
            VStack(spacing: DesignTokens.Spacing.sm) {
                // Single unified gesture supports BOTH quick tap (hands-free) AND press-and-hold (walkie-talkie).
                ZStack {
                    Circle()
                        .fill(DesignTokens.Colors.accent)
                        .frame(width: 68, height: 68)
                        .scaleEffect(isHoldingMic ? 1.06 : 1.0)
                    Image(systemName: "mic.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(DesignTokens.Colors.accentOnSolid)
                }
                .contentShape(Circle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            guard !isHoldingMic else { return }
                            isHoldingMic = true
                            micPressStartDate = Date()
                            onStartDictation()
                        }
                        .onEnded { _ in
                            let elapsed = micPressStartDate.map { Date().timeIntervalSince($0) } ?? 0
                            isHoldingMic = false
                            micPressStartDate = nil
                            if elapsed >= 0.48 {
                                onStopDictation()
                            }
                        }
                )
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(KeyboardL10n.tr("kb.a11y.dictate"))

                Text(client.errorMessage ?? KeyboardL10n.tr("kb.armed.hint"))
                    .font(.caption)
                    .foregroundStyle(client.errorMessage != nil ? DesignTokens.Colors.recordingText : DesignTokens.Colors.inkSecondary)
                    .lineLimit(1)
            }

        case .recording:
            VStack(spacing: DesignTokens.Spacing.sm) {
                Text(client.liveText.isEmpty ? KeyboardL10n.tr("kb.recording.listening") : client.liveText)
                    .font(.subheadline)
                    .foregroundStyle(client.liveText.isEmpty ? DesignTokens.Colors.inkSecondary : DesignTokens.Colors.inkPrimary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, DesignTokens.Spacing.md)
                    .padding(.vertical, DesignTokens.Spacing.xs)
                    .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                            .stroke(DesignTokens.Colors.recording.opacity(DesignTokens.Opacity.borderError), lineWidth: 1)
                    )

                HStack(spacing: DesignTokens.Spacing.lg) {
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
                    .accessibilityLabel(KeyboardL10n.tr("kb.a11y.cancel"))

                    keyboardWaveform

                    Button {
                        onStopDictation()
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.xs) {
                            Image(systemName: "stop.fill")
                                .font(.caption.weight(.bold))
                            Text(KeyboardL10n.tr("kb.recording.insert"))
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(DesignTokens.Colors.recordingOnSolid)
                        .padding(.horizontal, DesignTokens.Spacing.lg)
                        .frame(minHeight: DesignTokens.Target.touch)
                        .background(DesignTokens.Colors.recording, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(KeyboardL10n.tr("kb.recording.insert"))
                }
            }

        case .transcribing:
            HStack(spacing: DesignTokens.Spacing.sm) {
                ProgressView()
                    .tint(DesignTokens.Colors.accentTeal)
                Text(KeyboardL10n.tr("kb.transcribing.label"))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(DesignTokens.Colors.inkPrimary)
            }
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .frame(minHeight: DesignTokens.Target.touch)
            .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                    .stroke(DesignTokens.Colors.accentTeal.opacity(DesignTokens.Opacity.borderAccent), lineWidth: 1)
            )
        }
    }

    private var keyboardWaveform: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            ForEach(Array(client.levels.enumerated()), id: \.offset) { _, lvl in
                let clamped = CGFloat(min(max(lvl, 0.12), 1.0))
                Capsule()
                    .fill(DesignTokens.Colors.recordingText)
                    .frame(width: 4, height: 6 + clamped * 24)
            }
        }
        .frame(height: 32)
        .animation(.easeOut(duration: 0.1), value: client.levels)
    }

    // MARK: - Bottom Utility Bar (Globe, Undo, Space, Backspace, Return)

    private var bottomUtilityRow: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            if hasNextKeyboardButton {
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
                .accessibilityLabel(KeyboardL10n.tr("kb.a11y.next_keyboard"))
            }

            if canUndoInsertion {
                Button {
                    onUndoInsertion()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.accent)
                        .frame(width: DesignTokens.Target.touch, height: DesignTokens.Target.touch)
                        .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                                .stroke(DesignTokens.Colors.border, lineWidth: 1)
                        )
                }
                .accessibilityLabel(KeyboardL10n.tr("kb.a11y.undo"))
            }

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

            // Backspace with press-and-hold repeat
            Image(systemName: "delete.left")
                .font(.body.weight(.medium))
                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                .frame(width: DesignTokens.Target.touch + 6, height: DesignTokens.Target.touch)
                .background(
                    isHoldingBackspace ? DesignTokens.Colors.surfaceSecondary : DesignTokens.Colors.surface,
                    in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                        .stroke(DesignTokens.Colors.border, lineWidth: 1)
                )
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            guard !isHoldingBackspace else { return }
                            isHoldingBackspace = true
                            onBackspaceTap()
                            onBackspaceHoldStart()
                        }
                        .onEnded { _ in
                            isHoldingBackspace = false
                            onBackspaceHoldEnd()
                        }
                )
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(KeyboardL10n.tr("kb.a11y.backspace"))

            Button {
                onReturn()
            } label: {
                Text(returnKeyTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.accentOnSolid)
                    .padding(.horizontal, DesignTokens.Spacing.md)
                    .frame(minWidth: 64, minHeight: DesignTokens.Target.touch)
                    .background(DesignTokens.Colors.accent, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }
}
