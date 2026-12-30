import SwiftUI
import Translation
import UIKit

private extension VerticalAlignment {
    enum DockCircleCenter: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat {
            context[VerticalAlignment.center]
        }
    }
    static let dockCircleCenter = VerticalAlignment(DockCircleCenter.self)
}

struct DictateView: View {
    @Bindable var controller: DictationController
    @Bindable var meetingController: MeetingController
    let onOpenMeetingSetup: () -> Void
    let onOpenActiveRecordDetail: (UUID) -> Void

    private let keyboardServer = KeyboardSessionServer.shared
    @FocusState private var editorFocused: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var hasTranscript: Bool {
        !controller.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasTranslation: Bool {
        !controller.translatedTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isWideLayout: Bool {
        horizontalSizeClass == .regular && !dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                let useScrollLayout = dynamicTypeSize.isAccessibilitySize || geo.size.height < 520

                ZStack {
                    DesignTokens.Colors.background.ignoresSafeArea()

                    if useScrollLayout {
                        VStack(spacing: 0) {
                            ScrollView {
                                VStack(spacing: DesignTokens.Spacing.md) {
                                    languageBar
                                    statusOrErrorBanner
                                    workspaceCard(scrollableParent: true)
                                        .frame(minHeight: controller.translationTarget.isEnabled
                                               ? DesignTokens.Target.minAccessibilitySplitHeight
                                               : DesignTokens.Target.minAccessibilityEditorHeight)
                                    if hasTranscript && controller.phase != .recording && !editorFocused {
                                        primaryActionBar
                                    }
                                }
                                .padding(.horizontal, DesignTokens.Spacing.lg)
                                .padding(.top, DesignTokens.Spacing.xs)
                                .padding(.bottom, DesignTokens.Spacing.md)
                            }
                            if !editorFocused {
                                Divider().overlay(DesignTokens.Colors.border)
                                recordDock
                                    .padding(.horizontal, DesignTokens.Spacing.lg)
                                    .padding(.vertical, DesignTokens.Spacing.sm)
                                    .frame(maxWidth: .infinity)
                                    .background(DesignTokens.Colors.background)
                            }
                        }
                        .frame(maxWidth: DesignTokens.Target.readableMaxWidth, maxHeight: .infinity)
                    } else {
                        VStack(spacing: DesignTokens.Spacing.md) {
                            languageBar
                            statusOrErrorBanner
                            workspaceCard(scrollableParent: false)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .layoutPriority(1)
                            if hasTranscript && controller.phase != .recording && !editorFocused {
                                primaryActionBar
                            }
                            if !editorFocused {
                                recordDock
                            }
                        }
                        .padding(.horizontal, isWideLayout ? DesignTokens.Spacing.xxl : DesignTokens.Spacing.lg)
                        .padding(.top, DesignTokens.Spacing.xs)
                        .padding(.bottom, DesignTokens.Spacing.md)
                        .frame(
                            maxWidth: isWideLayout && controller.translationTarget.isEnabled
                                ? DesignTokens.Target.wideReadableMaxWidth
                                : DesignTokens.Target.readableMaxWidth,
                            maxHeight: .infinity,
                            alignment: .top
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle(L10n.tr("app.name"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    statusBadge
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if hasTranscript && controller.phase == .idle {
                        Button(L10n.tr("common.new")) {
                            editorFocused = false
                            controller.startNewDictationSession()
                        }
                        .fontWeight(.medium)
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button(L10n.tr("common.done")) {
                        editorFocused = false
                    }
                    .fontWeight(.semibold)
                }
            }
            .translationTask(controller.translationDownloadConfiguration) { session in
                await controller.completeTranslationPackDownload(session: session)
            }
        }
    }

    // MARK: - Status Indicator

    private var statusBadge: some View {
        let info = statusDescriptor
        return HStack(spacing: DesignTokens.Spacing.xs) {
            Image(systemName: info.icon)
                .imageScale(.small)
            Text(info.text.uppercased())
                .font(.caption2.weight(.semibold))
                .fontDesign(.monospaced)
                .tracking(0.8)
                .lineLimit(1)
        }
        .foregroundStyle(info.color)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    private var statusDescriptor: (icon: String, text: String, color: Color) {
        switch controller.phase {
        case .recording:
            return (
                "dot.radiowaves.left.and.right",
                controller.liveStreamingEnabled ? L10n.tr("dictate.status.live") : L10n.tr("dictate.status.listening"),
                DesignTokens.Colors.recordingText
            )
        case .starting:
            return ("mic.fill", L10n.tr("dictate.status.listening"), DesignTokens.Colors.accent)
        case .stopping, .transcribing:
            return ("sparkles", L10n.tr("dictate.status.refining"), DesignTokens.Colors.accentTeal)
        case .loadingModel:
            return ("arrow.down.circle", L10n.tr("dictate.status.loading"), DesignTokens.Colors.inkSecondary)
        case .error:
            return ("exclamationmark.triangle.fill", L10n.tr("dictate.status.error"), DesignTokens.Colors.recordingText)
        case .idle:
            return ("lock.shield.fill", L10n.tr("dictate.status.local"), DesignTokens.Colors.success)
        }
    }

    // MARK: - Adaptive Language Bar

    private var languageBar: some View {
        AdaptiveRow(spacing: DesignTokens.Spacing.sm) {
            sourceLanguageMenu
            if controller.canSwapLanguages {
                swapButton
            }
            targetLanguageMenu
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vokel.dictate.languageBar")
    }

    private var sourceLanguageMenu: some View {
        Menu {
            ForEach(DictationLanguage.allCases) { lang in
                Button {
                    controller.selectedLanguage = lang
                } label: {
                    if controller.selectedLanguage == lang {
                        Label(lang.displayName, systemImage: "checkmark")
                    } else {
                        Text(lang.displayName)
                    }
                }
            }
        } label: {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Image(systemName: "globe")
                    .imageScale(.small)
                Text(sourceLanguageButtonLabel)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: DesignTokens.Spacing.xs)
                Image(systemName: "chevron.up.chevron.down")
                    .imageScale(.small)
                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
            }
            .foregroundStyle(DesignTokens.Colors.inkPrimary)
            .padding(.horizontal, DesignTokens.Spacing.md)
            .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch)
            .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                    .stroke(DesignTokens.Colors.border, lineWidth: 1)
            )
        }
        .accessibilityLabel(L10n.tr("dictate.a11y.source_lang", controller.selectedLanguage.displayName))
    }

    private var sourceLanguageButtonLabel: String {
        if controller.selectedLanguage == .auto {
            if let detected = controller.liveDetectedLanguage, controller.phase == .recording {
                return L10n.tr("lang.auto.detected", detected.uppercased())
            }
            return L10n.tr("lang.auto.button")
        }
        return controller.selectedLanguage.displayName
    }

    private var swapButton: some View {
        Button {
            controller.swapLanguages()
        } label: {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    Label(L10n.tr("dictate.swap_languages"), systemImage: "arrow.left.arrow.right")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.accent)
                        .padding(.horizontal, DesignTokens.Spacing.md)
                        .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch)
                } else {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(DesignTokens.Colors.accent)
                        .frame(width: DesignTokens.Target.touch, height: DesignTokens.Target.touch)
                }
            }
            .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                    .stroke(DesignTokens.Colors.border, lineWidth: 1)
            )
        }
        .accessibilityLabel(L10n.tr("dictate.a11y.swap_languages"))
    }

    private var targetLanguageMenu: some View {
        Menu {
            ForEach(TranslationTarget.allCases.filter {
                $0 == .off || controller.selectedLanguage == .auto || $0.languageCode != controller.selectedLanguage.rawValue
            }) { target in
                Button {
                    controller.translationTarget = target
                } label: {
                    if controller.translationTarget == target {
                        Label(target.displayName, systemImage: "checkmark")
                    } else {
                        Text(target.displayName)
                    }
                }
            }
        } label: {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Image(systemName: "translate")
                    .imageScale(.small)
                    .foregroundStyle(controller.translationTarget.isEnabled ? DesignTokens.Colors.accentTeal : DesignTokens.Colors.inkSecondary)
                Text(controller.translationTarget.isEnabled ? controller.translationTarget.displayName : L10n.tr("translation.translate"))
                    .font(.subheadline.weight(controller.translationTarget.isEnabled ? .semibold : .medium))
                    .foregroundStyle(controller.translationTarget.isEnabled ? DesignTokens.Colors.inkPrimary : DesignTokens.Colors.inkSecondary)
                    .lineLimit(1)
                Spacer(minLength: DesignTokens.Spacing.xs)
                Image(systemName: "chevron.up.chevron.down")
                    .imageScale(.small)
                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
            }
            .padding(.horizontal, DesignTokens.Spacing.md)
            .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch)
            .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                    .stroke(
                        controller.translationTarget.isEnabled
                            ? DesignTokens.Colors.accentTeal.opacity(DesignTokens.Opacity.borderAccent)
                            : DesignTokens.Colors.border,
                        lineWidth: 1
                    )
            )
        }
        .accessibilityLabel(L10n.tr("dictate.a11y.target_lang", controller.translationTarget.displayName))
    }

    // MARK: - Banners (Copied / Feedback / Error)

    @ViewBuilder
    private var statusOrErrorBanner: some View {
        if case .error(let message) = controller.phase {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(DesignTokens.Colors.recording)
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(DesignTokens.Colors.inkPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if controller.microphonePermissionDenied,
                   let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                    Button {
                        UIApplication.shared.open(settingsURL)
                    } label: {
                        Label(L10n.tr("common.open_settings"), systemImage: "gear")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(DesignTokens.Colors.accentOnSolid)
                            .frame(minHeight: DesignTokens.Target.touch)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(DesignTokens.Spacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DesignTokens.Colors.recording.opacity(DesignTokens.Opacity.subtleFill), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                    .stroke(DesignTokens.Colors.recording.opacity(DesignTokens.Opacity.borderError), lineWidth: 1)
            )
        } else if let copiedMsg = controller.copiedBannerText {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(DesignTokens.Colors.success)
                Text(copiedMsg)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(DesignTokens.Colors.inkPrimary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, DesignTokens.Spacing.sm)
            .background(DesignTokens.Colors.success.opacity(DesignTokens.Opacity.subtleFill), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
        } else if let msg = controller.feedbackMessage {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(DesignTokens.Colors.accentTeal)
                Text(msg)
                    .font(.footnote)
                    .foregroundStyle(DesignTokens.Colors.inkPrimary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, DesignTokens.Spacing.sm)
            .background(DesignTokens.Colors.surfaceSecondary, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                    .stroke(DesignTokens.Colors.border, lineWidth: 1)
            )
        } else if keyboardServer.isArmed {
            let mins = max(0, keyboardServer.remainingStandbySeconds) / 60
            let secs = max(0, keyboardServer.remainingStandbySeconds) % 60
            let clock = String(format: "%d:%02d", mins, secs)
            keyboardArmedBanner(clock: clock)
        }
    }

    @ViewBuilder
    private func keyboardArmedBanner(clock: String) -> some View {
        let titleText = L10n.tr("keyboard.banner.title", clock)
        let stopLabel = L10n.tr("keyboard.banner.stop")

        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Image(systemName: "keyboard.badge.ellipsis")
                            .foregroundStyle(DesignTokens.Colors.accentTeal)
                            .accessibilityHidden(true)
                        Text(titleText)
                            .font(.footnote.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(DesignTokens.Colors.inkPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button(stopLabel) {
                        Task { await keyboardServer.disarmSession() }
                    }
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.bordered)
                    .frame(minHeight: DesignTokens.Target.touch)
                    .accessibilityIdentifier("vokel.dictate.keyboardStopButton")
                }
                .padding(DesignTokens.Spacing.md)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Image(systemName: "keyboard.badge.ellipsis")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DesignTokens.Colors.accentTeal)
                            .accessibilityHidden(true)
                        Text(titleText)
                            .font(.footnote.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(DesignTokens.Colors.inkPrimary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: DesignTokens.Spacing.xs)
                        keyboardStopPillButton(stopLabel)
                    }
                    .padding(.horizontal, DesignTokens.Spacing.md)
                    .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch, alignment: .leading)

                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Image(systemName: "keyboard.badge.ellipsis")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DesignTokens.Colors.accentTeal)
                            .accessibilityHidden(true)
                        Text(titleText)
                            .font(.footnote.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(DesignTokens.Colors.inkPrimary)
                            .lineLimit(2)
                        Spacer(minLength: DesignTokens.Spacing.xs)
                        keyboardStopPillButton(stopLabel)
                    }
                    .padding(.horizontal, DesignTokens.Spacing.md)
                    .padding(.vertical, DesignTokens.Spacing.xs)
                    .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch, alignment: .leading)
                }
            }
        }
        .background(
            DesignTokens.Colors.accentTeal.opacity(DesignTokens.Opacity.subtleFill),
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                .stroke(DesignTokens.Colors.accentTeal.opacity(DesignTokens.Opacity.borderAccent), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityHint(L10n.tr("keyboard.banner.subtitle"))
        .accessibilityIdentifier("vokel.dictate.keyboardBanner")
    }

    private func keyboardStopPillButton(_ title: String) -> some View {
        Button {
            Task { await keyboardServer.disarmSession() }
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                .padding(.horizontal, DesignTokens.Spacing.md)
                .padding(.vertical, DesignTokens.Spacing.xs)
                .background(DesignTokens.Colors.surfaceSecondary, in: Capsule())
                .overlay(Capsule().stroke(DesignTokens.Colors.border, lineWidth: 1))
                .frame(minWidth: DesignTokens.Target.touch, minHeight: DesignTokens.Target.touch)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityIdentifier("vokel.dictate.keyboardStopButton")
    }

    // MARK: - Unified Workspace Card (Stacked on iPhone, Side-by-Side on iPad Regular)

    private func workspaceCard(scrollableParent: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if controller.translationTarget.isEnabled && !editorFocused && isWideLayout {
                HStack(alignment: .top, spacing: 0) {
                    transcriptPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Divider().overlay(DesignTokens.Colors.border)
                    translationPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let paneMinHeight: CGFloat = scrollableParent
                    ? DesignTokens.Target.minEditorHeight
                    : 76
                transcriptPane
                    .frame(maxWidth: .infinity, minHeight: paneMinHeight, maxHeight: .infinity)

                if controller.translationTarget.isEnabled && !editorFocused {
                    Divider().overlay(DesignTokens.Colors.border)
                    translationPane
                        .frame(maxWidth: .infinity, minHeight: paneMinHeight, maxHeight: .infinity)
                }
            }

            if !controller.lastContextualChanges.isEmpty && controller.phase == .idle && !editorFocused {
                Divider().overlay(DesignTokens.Colors.border)
                contextualRefinementRow
            }

            if let firstSuggestion = controller.suggestedTerms.first, controller.phase != .recording {
                Divider().overlay(DesignTokens.Colors.border)
                suggestionRow(firstSuggestion)
            }
        }
        .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.large, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.large, style: .continuous)
                .stroke(DesignTokens.Colors.border, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var transcriptPane: some View {
        if controller.phase == .recording {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                        HStack(spacing: DesignTokens.Spacing.xs) {
                            Image(systemName: "waveform")
                                .font(.caption)
                                .foregroundStyle(DesignTokens.Colors.recordingText)
                            Text(livePaneHeader.uppercased())
                                .font(.caption2.weight(.semibold))
                                .fontDesign(.monospaced)
                                .tracking(1.0)
                                .foregroundStyle(DesignTokens.Colors.inkSecondary)
                            Spacer(minLength: 0)
                        }

                        if controller.livePreviewFullTranscript.isEmpty {
                            Text(controller.liveStreamingEnabled
                                 ? L10n.tr("dictate.live.placeholder")
                                 : L10n.tr("dictate.live.listening_placeholder"))
                                .font(.body)
                                .foregroundStyle(DesignTokens.Colors.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            liveAttributedTranscriptText
                                .font(.body)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        Color.clear.frame(height: 1).id("liveBottom")
                    }
                    .padding(DesignTokens.Spacing.lg)
                }
                .onChange(of: controller.livePreviewFullTranscript) { _, _ in
                    proxy.scrollTo("liveBottom", anchor: .bottom)
                }
            }
        } else {
            ZStack(alignment: .topLeading) {
                if !hasTranscript && !editorFocused {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                        Text(L10n.tr("dictate.ready.title"))
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(DesignTokens.Colors.inkPrimary)
                            .lineLimit(1)
                        Text(controller.translationTarget.isEnabled
                             ? L10n.tr("dictate.ready.bilingual", controller.selectedLanguage.displayName, controller.translationTarget.displayName)
                             : L10n.tr("dictate.ready.body"))
                            .font(.subheadline)
                            .foregroundStyle(DesignTokens.Colors.inkSecondary)
                            .lineLimit(3)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(DesignTokens.Spacing.md)
                    .allowsHitTesting(false)
                }

                TextEditor(text: Binding(
                    get: { controller.transcript },
                    set: { newValue in
                        controller.transcript = newValue
                        controller.userDidEditTranscript(newValue)
                    }
                ))
                .focused($editorFocused)
                .font(.body)
                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, DesignTokens.Spacing.md)
                .padding(.vertical, DesignTokens.Spacing.sm)
                .accessibilityLabel(L10n.tr("dictate.a11y.editor"))
            }
        }
    }

    private var livePaneHeader: String {
        if let code = controller.liveDetectedLanguage {
            return L10n.tr("dictate.live.header", DictationLanguage.displayName(forCode: code))
        }
        return L10n.tr("dictate.live.detecting")
    }

    private var liveAttributedTranscriptText: Text {
        let base = controller.liveBaseTranscript
        let committed = controller.effectiveLiveCommittedDisplay
        let partial = controller.livePartialText.trimmingCharacters(in: .whitespacesAndNewlines)
        let lang = controller.liveDetectedLanguage ?? "fr"
        let sep = TinyASRFormatter.isSpacelessLanguage(lang) ? "" : " "

        var stableText = base
        if !committed.isEmpty {
            if stableText.isEmpty {
                stableText = committed
            } else {
                stableText += Continuation.join(stableText, committed)
            }
        }

        if stableText.isEmpty {
            return Text(partial).foregroundStyle(DesignTokens.Colors.inkSecondary)
        }
        if partial.isEmpty {
            return Text(stableText).foregroundStyle(DesignTokens.Colors.inkPrimary)
        }

        let partialPrefix = committed.isEmpty ? Continuation.join(stableText, partial) : (sep + partial)
        let stablePart = Text(stableText).foregroundStyle(DesignTokens.Colors.inkPrimary)
        let partialPart = Text(partialPrefix).foregroundStyle(DesignTokens.Colors.inkSecondary)
        return Text("\(stablePart)\(partialPart)")
    }

    // MARK: - Translation Pane

    private var translationPane: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: "translate")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.accentTeal)
                Text(L10n.tr("dictate.translation.header", controller.translationTarget.displayName).uppercased())
                    .font(.caption2.weight(.semibold))
                    .fontDesign(.monospaced)
                    .tracking(1.0)
                    .foregroundStyle(DesignTokens.Colors.accentTeal)
                    .lineLimit(1)
                if controller.isTranslating {
                    ProgressView()
                        .tint(DesignTokens.Colors.accentTeal)
                        .controlSize(.mini)
                }
                Spacer(minLength: 0)
                if hasTranslation && controller.phase == .idle,
                   let targetCode = controller.translationTarget.languageCode {
                    let speaking = controller.speechReadout.isSpeaking(sourceID: "dictate.translation")
                    Button {
                        controller.toggleSpeakCurrentTranslation()
                    } label: {
                        Image(systemName: speaking ? "stop.fill" : "speaker.wave.2.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(speaking ? DesignTokens.Colors.recordingText : DesignTokens.Colors.accentTeal)
                            .frame(width: DesignTokens.Target.touch, height: DesignTokens.Target.touch)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        speaking
                            ? L10n.tr("speech.a11y.stop")
                            : L10n.tr("speech.a11y.speak_translation", DictationLanguage.displayName(forCode: targetCode))
                    )
                    .accessibilityIdentifier("vokel.dictate.speakTranslation")
                }
            }
            .padding(.leading, DesignTokens.Spacing.lg)
            .padding(.trailing, hasTranslation && controller.phase == .idle ? DesignTokens.Spacing.xs : DesignTokens.Spacing.lg)
            .padding(.top, hasTranslation && controller.phase == .idle ? DesignTokens.Spacing.xs : DesignTokens.Spacing.md)

            ScrollView {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    switch controller.translationPackStatus {
                    case .needsDownload:
                        Text(L10n.tr("dictate.translation.needs_download", controller.translationTarget.displayName))
                            .font(.footnote)
                            .foregroundStyle(DesignTokens.Colors.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button {
                            controller.requestTranslationPackDownload()
                        } label: {
                            Label(L10n.tr("dictate.translation.download_button"), systemImage: "arrow.down.circle.fill")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(DesignTokens.Colors.accentOnSolid)
                                .frame(minHeight: DesignTokens.Target.touch)
                        }
                        .buttonStyle(.borderedProminent)

                    case .unsupported:
                        if hasTranslation {
                            Text(controller.translatedTranscript)
                                .font(.body)
                                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Text(L10n.tr("dictate.translation.unsupported"))
                            .font(.footnote)
                            .foregroundStyle(DesignTokens.Colors.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)

                    case .sameLanguage:
                        Text(L10n.tr("dictate.translation.same_language", controller.translationTarget.displayName))
                            .font(.footnote)
                            .foregroundStyle(DesignTokens.Colors.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)

                    case .checking:
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            ProgressView().controlSize(.small)
                            Text(L10n.tr("dictate.translation.checking"))
                                .font(.footnote)
                                .foregroundStyle(DesignTokens.Colors.inkSecondary)
                        }

                    case .installed, .inactive:
                        if hasTranslation {
                            Text(controller.translatedTranscript)
                                .font(.body)
                                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            Text(controller.phase == .recording
                                 ? L10n.tr("dictate.translation.live_placeholder")
                                 : L10n.tr("dictate.translation.idle_placeholder"))
                                .font(.body)
                                .foregroundStyle(DesignTokens.Colors.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.bottom, DesignTokens.Spacing.md)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(DesignTokens.Colors.surfaceSecondary.opacity(DesignTokens.Opacity.paneTint))
    }

    private var contextualRefinementRow: some View {
        let summary = controller.lastContextualChanges
            .prefix(2)
            .map { "\($0.original) → \($0.replacement)" }
            .joined(separator: ", ")
        let extra = controller.lastContextualChanges.count > 2
            ? " (+\(controller.lastContextualChanges.count - 2))"
            : ""

        return AdaptiveRow(spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Image(systemName: "sparkles")
                    .foregroundStyle(DesignTokens.Colors.accentTeal)
                Text(L10n.tr("dictate.context.banner", "\(summary)\(extra)"))
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(DesignTokens.Colors.inkPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            HStack(spacing: DesignTokens.Spacing.xs) {
                Button(L10n.tr("common.undo")) {
                    controller.undoContextualRefinement()
                }
                .font(.footnote.weight(.semibold))
                .buttonStyle(.bordered)
                .frame(minHeight: DesignTokens.Target.touch)

                Button {
                    controller.dismissContextualChangesBanner()
                } label: {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.inkSecondary)
                        .frame(minWidth: DesignTokens.Target.touch, minHeight: DesignTokens.Target.touch)
                }
                .accessibilityLabel(L10n.tr("dictate.context.a11y.dismiss"))
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.xs)
        .background(DesignTokens.Colors.surfaceSecondary.opacity(DesignTokens.Opacity.bannerTint))
    }

    private func suggestionRow(_ change: VocabularyStore.Change) -> some View {
        AdaptiveRow(spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Image(systemName: "text.badge.plus")
                    .foregroundStyle(DesignTokens.Colors.accent)
                Text(L10n.tr("dictate.vocab.suggest", change.term))
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(DesignTokens.Colors.inkPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            HStack(spacing: DesignTokens.Spacing.xs) {
                Button(L10n.tr("common.add")) {
                    controller.acceptSuggestedTerm(change)
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(DesignTokens.Colors.accentOnSolid)
                .buttonStyle(.borderedProminent)
                .frame(minHeight: DesignTokens.Target.touch)

                Button {
                    controller.dismissSuggestedTerm(change)
                } label: {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.inkSecondary)
                        .frame(minWidth: DesignTokens.Target.touch, minHeight: DesignTokens.Target.touch)
                }
                .accessibilityLabel(L10n.tr("dictate.vocab.a11y.dismiss", change.term))
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.xs)
        .background(DesignTokens.Colors.surfaceSecondary.opacity(DesignTokens.Opacity.bannerTint))
    }

    // MARK: - Simplified Action Bar (1 Primary CTA + Play + 1 Overflow Menu)

    private var primaryActionBar: some View {
        AdaptiveRow(spacing: DesignTokens.Spacing.sm) {
            if controller.translationTarget.isEnabled && hasTranslation {
                Button {
                    controller.copyCurrentTranslation()
                } label: {
                    Label(L10n.tr("dictate.action.copy_translation_short", controller.translationTarget.shortLabel), systemImage: "doc.on.doc")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .foregroundStyle(DesignTokens.Colors.accentOnSolid)
                        .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch)
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button {
                    controller.copyCurrentTranscript(silent: false)
                } label: {
                    Label(L10n.tr("common.copy"), systemImage: "doc.on.doc")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .foregroundStyle(DesignTokens.Colors.accentOnSolid)
                        .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch)
                }
                .buttonStyle(.borderedProminent)
            }

            HStack(spacing: DesignTokens.Spacing.sm) {
                if let filename = controller.activeAudioFilename {
                    let isPlaying = controller.playback.isPlaying(filename)
                    Button {
                        controller.playback.togglePlay(filename: filename)
                    } label: {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: DesignTokens.Target.touch, height: DesignTokens.Target.touch)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel(isPlaying ? L10n.tr("dictate.a11y.pause_audio") : L10n.tr("dictate.a11y.play_audio"))
                }

                Menu {
                    if controller.translationTarget.isEnabled && hasTranslation {
                        let speakingTr = controller.speechReadout.isSpeaking(sourceID: "dictate.translation")
                        Button {
                            controller.toggleSpeakCurrentTranslation()
                        } label: {
                            Label(
                                speakingTr ? L10n.tr("speech.action.stop") : L10n.tr("speech.action.speak_translation"),
                                systemImage: speakingTr ? "stop.fill" : "speaker.wave.2"
                            )
                        }
                    }

                    let speakingOrig = controller.speechReadout.isSpeaking(sourceID: "dictate.transcript")
                    Button {
                        controller.toggleSpeakCurrentTranscript()
                    } label: {
                        Label(
                            speakingOrig ? L10n.tr("speech.action.stop") : L10n.tr("speech.action.speak_transcript"),
                            systemImage: speakingOrig ? "stop.fill" : "speaker.wave.2"
                        )
                    }

                    Divider()

                    if controller.translationTarget.isEnabled && hasTranslation {
                        Button {
                            controller.copyCurrentTranscript(silent: false)
                        } label: {
                            Label(L10n.tr("dictate.action.copy_original"), systemImage: "doc.on.doc")
                        }
                    }

                    ShareLink(item: hasTranslation ? controller.translatedTranscript : controller.transcript) {
                        Label(
                            hasTranslation ? L10n.tr("dictate.action.share_translation") : L10n.tr("dictate.action.share_text"),
                            systemImage: "square.and.arrow.up"
                        )
                    }

                    if hasTranslation {
                        ShareLink(item: controller.transcript) {
                            Label(L10n.tr("dictate.action.share_original"), systemImage: "square.and.arrow.up")
                        }
                    }

                    if let filename = controller.activeAudioFilename {
                        ShareLink(item: AudioStorage.fileURL(for: filename)) {
                            Label(L10n.tr("dictate.action.export_audio"), systemImage: "waveform")
                        }
                    }

                    if let activeID = controller.activeRecordID {
                        Divider()
                        Button {
                            onOpenActiveRecordDetail(activeID)
                        } label: {
                            Label(L10n.tr("dictate.action.open_detail"), systemImage: "doc.text.magnifyingglass")
                        }
                    }

                    Divider()
                    Button {
                        editorFocused = false
                        controller.startNewDictationSession()
                    } label: {
                        Label(L10n.tr("dictate.action.new_dictation"), systemImage: "square.and.pencil")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: DesignTokens.Target.touch, height: DesignTokens.Target.touch)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel(L10n.tr("common.more_actions"))
            }
        }
    }

    // MARK: - Bottom Record Dock (Quick Dictation + Meeting Entry)

    private var recordDock: some View {
        VStack(spacing: DesignTokens.Spacing.md) {
            WaveformView(
                phase: controller.phase,
                levels: controller.audioLevels,
                elapsed: controller.recordingElapsed
            )

            HStack(alignment: .dockCircleCenter, spacing: DesignTokens.Spacing.xxl) {
                Group {
                    if controller.phase == .recording {
                        Button {
                            controller.cancelRecording()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                                .frame(width: DesignTokens.Target.touch, height: DesignTokens.Target.touch)
                                .background(DesignTokens.Colors.surface, in: Circle())
                                .overlay(Circle().stroke(DesignTokens.Colors.border, lineWidth: 1))
                        }
                        .alignmentGuide(.dockCircleCenter) { $0[VerticalAlignment.center] }
                        .accessibilityLabel(L10n.tr("dictate.a11y.cancel_dictation"))
                    } else {
                        Color.clear
                            .frame(width: DesignTokens.Target.touch, height: DesignTokens.Target.touch)
                            .alignmentGuide(.dockCircleCenter) { $0[VerticalAlignment.center] }
                            .accessibilityHidden(true)
                    }
                }

                Button {
                    editorFocused = false
                    Task { await controller.toggleRecording() }
                } label: {
                    ZStack {
                        Circle()
                            .fill(primaryButtonFill)
                            .frame(width: DesignTokens.Target.recordButton, height: DesignTokens.Target.recordButton)

                        if controller.phase.isBusy {
                            ProgressView()
                                .tint(primaryButtonForeground)
                        } else {
                            Image(systemName: controller.phase == .recording ? "stop.fill" : "mic.fill")
                                .font(.title2.weight(.semibold))
                                .foregroundStyle(primaryButtonForeground)
                        }
                    }
                }
                .alignmentGuide(.dockCircleCenter) { $0[VerticalAlignment.center] }
                .disabled(controller.phase.isBusy)
                .accessibilityLabel(primaryButtonAccessibilityLabel)
                .accessibilityIdentifier("vokel.dictate.recordButton")

                Group {
                    if controller.phase == .idle {
                        Button {
                            editorFocused = false
                            onOpenMeetingSetup()
                        } label: {
                            VStack(spacing: DesignTokens.Spacing.xs) {
                                Image(systemName: "person.2.wave.2")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(DesignTokens.Colors.accentTeal)
                                    .frame(width: DesignTokens.Target.touch, height: DesignTokens.Target.touch)
                                    .background(DesignTokens.Colors.surface, in: Circle())
                                    .overlay(Circle().stroke(DesignTokens.Colors.accentTeal.opacity(DesignTokens.Opacity.borderAccent), lineWidth: 1))
                                    .alignmentGuide(.dockCircleCenter) { $0[VerticalAlignment.center] }
                                Text(L10n.tr("dictate.dock.meeting"))
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.tr("dictate.a11y.start_meeting"))
                        .accessibilityIdentifier("vokel.dictate.meetingButton")
                    } else {
                        Color.clear
                            .frame(width: DesignTokens.Target.touch, height: DesignTokens.Target.touch)
                            .alignmentGuide(.dockCircleCenter) { $0[VerticalAlignment.center] }
                            .accessibilityHidden(true)
                    }
                }
            }

            Text(primaryButtonCaption)
                .font(.footnote)
                .foregroundStyle(DesignTokens.Colors.inkSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(.top, DesignTokens.Spacing.xs)
    }

    private var primaryButtonFill: Color {
        switch controller.phase {
        case .recording:
            return DesignTokens.Colors.recording
        case .starting, .stopping, .loadingModel, .transcribing:
            return DesignTokens.Colors.inkSecondary
        case .idle, .error:
            return DesignTokens.Colors.accent
        }
    }

    private var primaryButtonForeground: Color {
        switch controller.phase {
        case .recording:
            return DesignTokens.Colors.recordingOnSolid
        case .starting, .stopping, .loadingModel, .transcribing:
            return DesignTokens.Colors.recordingOnSolid
        case .idle, .error:
            return DesignTokens.Colors.accentOnSolid
        }
    }

    private var primaryButtonAccessibilityLabel: String {
        switch controller.phase {
        case .recording: return L10n.tr("dictate.a11y.stop_dictation")
        case .starting: return L10n.tr("dictate.status.listening")
        case .stopping, .transcribing: return L10n.tr("dictate.a11y.transcribing")
        case .loadingModel: return L10n.tr("dictate.a11y.loading_model")
        case .idle, .error: return L10n.tr("dictate.a11y.start_dictation")
        }
    }

    private var primaryButtonCaption: String {
        switch controller.phase {
        case .recording: return L10n.tr("dictate.caption.recording")
        case .starting: return L10n.tr("dictate.live.listening_placeholder")
        case .stopping, .transcribing: return L10n.tr("dictate.caption.transcribing")
        case .loadingModel(let name): return L10n.tr("dictate.caption.loading", name)
        case .idle, .error:
            return hasTranscript && controller.continuationEnabled
                ? L10n.tr("dictate.caption.continue")
                : L10n.tr("dictate.caption.tap")
        }
    }
}
