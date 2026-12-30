import AppIntents
import SwiftUI
import UIKit

struct SettingsView: View {
    @Bindable var controller: DictationController
    @Bindable private var keyboardServer = KeyboardSessionServer.shared
    @State private var confirmClearAudio = false

    private var activeInterfaceLanguageName: String {
        let code = Bundle.main.preferredLocalizations.first
            ?? Locale.current.language.languageCode?.identifier
            ?? "en"
        return Locale.current.localizedString(forLanguageCode: code)?.localizedCapitalized ?? code.uppercased()
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(L10n.tr("settings.spoken_language"), selection: $controller.selectedLanguage) {
                        ForEach(DictationLanguage.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }

                    Picker(L10n.tr("settings.live_translation"), selection: $controller.translationTarget) {
                        ForEach(TranslationTarget.allCases) { target in
                            Text(target.displayName).tag(target)
                        }
                    }

                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                        Toggle(L10n.tr("settings.auto_speak_translation"), isOn: $controller.autoSpeakTranslation)
                        Text(L10n.tr("settings.auto_speak_translation_note"))
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Colors.inkSecondary)
                    }

                    Picker(L10n.tr("settings.speech_rate"), selection: $controller.speechRatePreset) {
                        ForEach(SpeechRatePreset.allCases) { preset in
                            Text(preset.label).tag(preset)
                        }
                    }

                    Picker(L10n.tr("settings.speech_engine"), selection: $controller.selectedEngine) {
                        ForEach(SpeechEngineChoice.allCases) { choice in
                            Text(choice.rawValue).tag(choice)
                        }
                    }

                    Toggle(L10n.tr("settings.live_streaming"), isOn: $controller.liveStreamingEnabled)

                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                        Toggle(L10n.tr("settings.contextual_refinement"), isOn: $controller.contextualRefinementEnabled)
                        Text(contextualStatusNote)
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Colors.inkSecondary)
                    }

                    if controller.selectedEngine == .appleSpeech {
                        HStack {
                            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                                Text(L10n.tr("settings.apple_speech_pack"))
                                    .font(.body)
                                Text(controller.appleSpeechAssetInstalled
                                     ? L10n.tr("settings.apple_speech_installed")
                                     : L10n.tr("settings.apple_speech_missing"))
                                    .font(.caption)
                                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
                            }
                            Spacer(minLength: DesignTokens.Spacing.sm)
                            if controller.appleSpeechDownloading {
                                ProgressView()
                            } else if !controller.appleSpeechAssetInstalled {
                                Button(L10n.tr("common.download")) {
                                    controller.downloadAppleSpeechAsset()
                                }
                                .buttonStyle(.bordered)
                            } else {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(DesignTokens.Colors.success)
                            }
                        }
                    }

                    LabeledContent(L10n.tr("settings.bundled_packs")) {
                        Text("FR/DE + EN/ES/IT/PT")
                            .fontDesign(.monospaced)
                            .foregroundStyle(DesignTokens.Colors.inkSecondary)
                    }
                    LabeledContent(L10n.tr("settings.performance_cores")) {
                        Text(L10n.tr("settings.performance_cores_value", TinyASREngine.performanceCoreCount, TinyASREngine.libraryVersion))
                            .fontDesign(.monospaced)
                            .foregroundStyle(DesignTokens.Colors.inkSecondary)
                    }
                } header: {
                    Text(L10n.tr("settings.section.speech"))
                }
                .listRowBackground(DesignTokens.Colors.surface)
                .listRowSeparatorTint(DesignTokens.Colors.border)

                Section(L10n.tr("settings.section.vocabulary")) {
                    NavigationLink {
                        VocabularyView(vocabulary: controller.vocabulary)
                    } label: {
                        LabeledContent(L10n.tr("settings.manage_terms")) {
                            Text(L10n.tr("settings.active_terms_count", controller.vocabulary.activeCount))
                                .foregroundStyle(DesignTokens.Colors.inkSecondary)
                        }
                    }
                }
                .listRowBackground(DesignTokens.Colors.surface)
                .listRowSeparatorTint(DesignTokens.Colors.border)

                Section {
                    if UIDevice.current.userInterfaceIdiom == .phone {
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                            Label(L10n.tr("settings.action_button.title"), systemImage: "button.vertical.left.press")
                                .font(.headline)
                            Text(L10n.tr("settings.action_button.body"))
                                .font(.footnote)
                                .foregroundStyle(DesignTokens.Colors.inkSecondary)
                        }
                        .padding(.vertical, DesignTokens.Spacing.xs)
                    } else {
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                            Label(L10n.tr("settings.ipad_shortcuts.title"), systemImage: "sparkles.rectangle.stack")
                                .font(.headline)
                            Text(L10n.tr("settings.ipad_shortcuts.body"))
                                .font(.footnote)
                                .foregroundStyle(DesignTokens.Colors.inkSecondary)
                        }
                        .padding(.vertical, DesignTokens.Spacing.xs)
                    }

                    ShortcutsLink()
                        .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                        Label(L10n.tr("settings.keyboard.title"), systemImage: "keyboard")
                            .font(.headline)
                        Text(L10n.tr("settings.keyboard.body"))
                            .font(.footnote)
                            .foregroundStyle(DesignTokens.Colors.inkSecondary)

                        Picker(L10n.tr("settings.keyboard.standby_duration"), selection: $keyboardServer.standbyDuration) {
                            ForEach(KeyboardStandbyDuration.allCases) { duration in
                                Text(L10n.tr("duration.minutes", duration.minutes)).tag(duration)
                            }
                        }
                        .pickerStyle(.segmented)

                        AdaptiveRow(spacing: DesignTokens.Spacing.sm) {
                            Button {
                                Task {
                                    if keyboardServer.isArmed {
                                        await keyboardServer.disarmSession()
                                    } else {
                                        _ = await keyboardServer.armSession()
                                    }
                                }
                            } label: {
                                Label(
                                    keyboardServer.isArmed
                                        ? L10n.tr("settings.keyboard.disarm")
                                        : L10n.tr("settings.keyboard.arm_minutes", keyboardServer.standbyDuration.minutes),
                                    systemImage: keyboardServer.isArmed ? "power" : "mic.fill"
                                )
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(keyboardServer.isArmed ? DesignTokens.Colors.inkPrimary : DesignTokens.Colors.accentOnSolid)
                                .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(keyboardServer.isArmed ? DesignTokens.Colors.surfaceSecondary : DesignTokens.Colors.accent)
                            .accessibilityIdentifier("vokel.settings.keyboardArmButton")

                            if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                                Button {
                                    UIApplication.shared.open(settingsURL)
                                } label: {
                                    Label(L10n.tr("settings.keyboard.open_settings"), systemImage: "gear")
                                        .font(.footnote.weight(.semibold))
                                        .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch)
                                }
                                .buttonStyle(.bordered)
                            }
                        }

                        if let kbErr = keyboardServer.lastErrorMessage, !kbErr.isEmpty {
                            Text(kbErr)
                                .font(.caption)
                                .foregroundStyle(DesignTokens.Colors.recordingText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, DesignTokens.Spacing.xs)
                } header: {
                    Text(L10n.tr("settings.section.shortcuts"))
                }
                .listRowBackground(DesignTokens.Colors.surface)
                .listRowSeparatorTint(DesignTokens.Colors.border)

                Section {
                    Picker(L10n.tr("settings.appearance"), selection: $controller.themeMode) {
                        ForEach(AppThemeMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }

                    if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                        Button {
                            UIApplication.shared.open(settingsURL)
                        } label: {
                            LabeledContent(L10n.tr("settings.interface_language")) {
                                HStack(spacing: DesignTokens.Spacing.xs) {
                                    Text(activeInterfaceLanguageName)
                                        .foregroundStyle(DesignTokens.Colors.inkSecondary)
                                    Image(systemName: "arrow.up.forward.app")
                                        .font(.caption)
                                        .foregroundStyle(DesignTokens.Colors.inkSecondary)
                                }
                            }
                        }
                        .foregroundStyle(DesignTokens.Colors.inkPrimary)
                    }

                    Toggle(L10n.tr("settings.save_audio"), isOn: $controller.saveAudioEnabled)
                    LabeledContent(L10n.tr("settings.audio_storage")) {
                        Text(formattedAudioStorage)
                            .fontDesign(.monospaced)
                            .foregroundStyle(DesignTokens.Colors.inkSecondary)
                    }
                    if controller.savedAudioBytes > 0 {
                        Button(L10n.tr("settings.clear_audio"), role: .destructive) {
                            confirmClearAudio = true
                        }
                    }
                    Toggle(L10n.tr("settings.auto_copy"), isOn: $controller.autoCopy)
                    if controller.autoCopy {
                        Picker(L10n.tr("settings.copied_text_mode"), selection: $controller.autoCopyTarget) {
                            ForEach(AutoCopyTarget.allCases) { mode in
                                Text(mode.label).tag(mode)
                            }
                        }
                    }
                    Toggle(L10n.tr("settings.continuation"), isOn: $controller.continuationEnabled)
                    Toggle(L10n.tr("settings.prefer_builtin_mic"), isOn: $controller.preferBuiltInMic)
                    Toggle(L10n.tr("settings.sounds"), isOn: $controller.soundsEnabled)
                    Toggle(L10n.tr("settings.haptics"), isOn: $controller.hapticsEnabled)
                } header: {
                    Text(L10n.tr("settings.section.behavior"))
                } footer: {
                    Text(L10n.tr("settings.behavior_footer"))
                }
                .listRowBackground(DesignTokens.Colors.surface)
                .listRowSeparatorTint(DesignTokens.Colors.border)

                Section(L10n.tr("settings.section.privacy")) {
                    HStack(spacing: DesignTokens.Spacing.md) {
                        AcadieMarkView(size: 32)
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                            Text("Vokel")
                                .font(.headline)
                                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                            Text(L10n.tr("settings.about.product_by"))
                                .font(.caption)
                                .foregroundStyle(DesignTokens.Colors.inkSecondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.vertical, DesignTokens.Spacing.xs)

                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                        Label(
                            UIDevice.current.userInterfaceIdiom == .pad
                                ? L10n.tr("settings.privacy.ipad")
                                : L10n.tr("settings.privacy.iphone"),
                            systemImage: "lock.shield.fill"
                        )
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.success)
                        Text(L10n.tr("settings.privacy.body"))
                            .font(.footnote)
                            .foregroundStyle(DesignTokens.Colors.inkSecondary)
                    }
                    .padding(.vertical, DesignTokens.Spacing.xs)

                    NavigationLink(L10n.tr("settings.licenses.link")) {
                        LicensesView()
                    }
                }
                .listRowBackground(DesignTokens.Colors.surface)
                .listRowSeparatorTint(DesignTokens.Colors.border)
            }
            .scrollContentBackground(.hidden)
            .background(DesignTokens.Colors.background.ignoresSafeArea())
            .navigationTitle(L10n.tr("tab.settings"))
            .onAppear {
                controller.refreshSavedAudioStorage()
            }
            .confirmationDialog(
                L10n.tr("settings.clear_audio.confirm_title"),
                isPresented: $confirmClearAudio,
                titleVisibility: .visible
            ) {
                Button(L10n.tr("settings.clear_audio.confirm_action"), role: .destructive) {
                    controller.clearAllSavedAudio()
                }
                Button(L10n.tr("common.cancel"), role: .cancel) {}
            } message: {
                Text(L10n.tr("settings.clear_audio.confirm_message"))
            }
        }
    }

    private var formattedAudioStorage: String {
        ByteCountFormatter.string(fromByteCount: controller.savedAudioBytes, countStyle: .file)
    }

    private var contextualStatusNote: String {
        switch controller.contextualRefinerAvailability {
        case .available:
            return L10n.tr("settings.contextual_available")
        case .unavailable(let reason):
            return reason
        }
    }
}

private struct LicensesView: View {
    var body: some View {
        List {
            Section("Vokel") {
                Text(L10n.tr("settings.licenses.vokel_body"))
                    .font(.footnote)
            }
            .listRowBackground(DesignTokens.Colors.surface)
            Section("tinyasr & tinylid") {
                Text(L10n.tr("settings.licenses.tinyasr_body"))
                    .font(.footnote)
            }
            .listRowBackground(DesignTokens.Colors.surface)
            Section("Silero VAD") {
                Text(L10n.tr("settings.licenses.silero_body"))
                    .font(.footnote)
            }
            .listRowBackground(DesignTokens.Colors.surface)
        }
        .scrollContentBackground(.hidden)
        .background(DesignTokens.Colors.background.ignoresSafeArea())
        .navigationTitle(L10n.tr("settings.licenses.nav"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
