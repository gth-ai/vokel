import SwiftUI

/// Pre-report & post-meeting audio intelligence sheet:
/// lets the user declare participants & glossary, run 100% on-device CoreML voice diarization,
/// audition <=5-second solo clips to assign speaker names, optionally re-transcribe from `.m4a` with
/// custom vocabulary biasing, restore a previous transcript if needed, and launch structured report generation.
struct MeetingPrepareSheet: View {
    let recordID: UUID
    @Bindable var controller: DictationController
    @Bindable var meetingController: MeetingController
    let onStartReport: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var participantsInput = ""
    @State private var vocabularyInput = ""
    @State private var reportTemplate: MeetingReportTemplate = .auto
    @State private var editingSpeakerID: String?
    @State private var speakerNameDraft = ""
    @State private var showingRegenerateConfirm = false
    @State private var didSaveOnClose = false

    private var record: DictationRecord? {
        controller.history.record(for: recordID)
    }

    private var activeAudioWork: (stage: MeetingAudioProcessStage, progress: Double)? {
        meetingController.audioProcessingProgress[recordID]
    }

    private var audioWorkError: String? {
        meetingController.audioProcessingError[recordID]
    }

    private var parsedParticipants: [String] {
        MeetingController.splitCommaTerms(participantsInput, maxCount: 50)
    }

    private var reportAvailability: ContextRefinerAvailability {
        let code = record?.languageCode ?? "fr"
        return meetingController.reportAvailability(for: DictationLanguage(rawValue: code) ?? .fr)
    }

    private var hasNonEmptyTranscript: Bool {
        !(record?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    private var canGenerateReport: Bool {
        activeAudioWork == nil && reportAvailability.isAvailable && hasNonEmptyTranscript
    }

    var body: some View {
        NavigationStack {
            Form {
                // Section 1: Participants, glossary & report template
                Section {
                    TextField(L10n.tr("meeting.context.participants_placeholder"), text: $participantsInput)
                        .textInputAutocapitalization(.words)
                        .disabled(activeAudioWork != nil)
                        .accessibilityIdentifier("vokel.prepare.participantsField")

                    TextField(L10n.tr("meeting.context.vocabulary_placeholder"), text: $vocabularyInput)
                        .textInputAutocapitalization(.words)
                        .disabled(activeAudioWork != nil)
                        .accessibilityIdentifier("vokel.prepare.vocabularyField")

                    Picker(L10n.tr("meeting.setup.template_label"), selection: $reportTemplate) {
                        ForEach(MeetingReportTemplate.allCases) { tpl in
                            Text(tpl.label).tag(tpl)
                        }
                    }
                    .disabled(activeAudioWork != nil)
                } header: {
                    Text(L10n.tr("meeting.context.section_title"))
                } footer: {
                    Text(L10n.tr("meeting.prepare.context_footer"))
                }
                .listRowBackground(DesignTokens.Colors.surface)
                .listRowSeparatorTint(DesignTokens.Colors.border)

                // Section 2: On-device voice diarization & speaker naming (requires saved .m4a)
                if let record, let audioFilename = record.audioFilename {
                    Section {
                        if let work = activeAudioWork {
                            VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                                HStack(spacing: DesignTokens.Spacing.sm) {
                                    ProgressView()
                                        .tint(DesignTokens.Colors.accentTeal)
                                    Text(work.stage == .retranscribing
                                         ? L10n.tr("diarization.progress.retranscribing", Int((work.progress * 100).rounded()))
                                         : L10n.tr("diarization.progress.diarizing", Int((work.progress * 100).rounded())))
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(DesignTokens.Colors.inkPrimary)
                                    Spacer(minLength: 0)
                                    Button(L10n.tr("common.cancel"), role: .destructive) {
                                        meetingController.cancelAudioProcessing(for: recordID)
                                    }
                                    .font(.footnote.weight(.semibold))
                                    .frame(minHeight: DesignTokens.Target.touch)
                                }
                                ProgressView(value: work.progress, total: 1.0)
                                    .tint(DesignTokens.Colors.accentTeal)
                            }
                            .padding(.vertical, DesignTokens.Spacing.xs)
                        } else {
                            if let profiles = record.speakerProfiles, !profiles.isEmpty {
                                ForEach(profiles) { profile in
                                    speakerProfileRow(profile: profile, audioFilename: audioFilename)
                                }
                            }

                            if meetingController.isDiarizationSupported {
                                Button {
                                    saveContextOnly()
                                    meetingController.runLocalDiarization(for: recordID)
                                } label: {
                                    Label(
                                        (record.speakerProfiles?.isEmpty == false)
                                            ? L10n.tr("diarization.action.rerun")
                                            : L10n.tr("diarization.action.identify_voices"),
                                        systemImage: "person.2.wave.2"
                                    )
                                    .foregroundStyle(DesignTokens.Colors.accentTeal)
                                    .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch, alignment: .leading)
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("vokel.prepare.diarizeButton")
                            }

                            Button {
                                saveContextOnly()
                                meetingController.runRefinedRetranscription(for: recordID, alsoDiarize: meetingController.isDiarizationSupported)
                            } label: {
                                Label(
                                    L10n.tr("diarization.action.refined_retranscribe"),
                                    systemImage: "waveform.badge.magnifyingglass"
                                )
                                .foregroundStyle(DesignTokens.Colors.accent)
                                .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("vokel.prepare.retranscribeButton")

                            if record.previousTranscriptText != nil {
                                Button {
                                    if controller.history.restorePreviousTranscript(id: recordID) {
                                        controller.syncActiveRecordAfterExternalUpdate(recordID: recordID)
                                    }
                                } label: {
                                    Label(
                                        L10n.tr("diarization.action.restore_previous"),
                                        systemImage: "arrow.uturn.backward"
                                    )
                                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
                                    .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch, alignment: .leading)
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("vokel.prepare.restoreTranscriptButton")
                            }
                        }

                        if let err = audioWorkError {
                            HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(DesignTokens.Colors.recordingText)
                                Text(err)
                                    .font(.footnote)
                                    .foregroundStyle(DesignTokens.Colors.recordingText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    } header: {
                        Text(L10n.tr("diarization.section.title"))
                    } footer: {
                        Text(L10n.tr("diarization.section.footer"))
                    }
                    .listRowBackground(DesignTokens.Colors.surface)
                    .listRowSeparatorTint(DesignTokens.Colors.border)
                }
            }
            .scrollContentBackground(.hidden)
            .background(DesignTokens.Colors.background.ignoresSafeArea())
            .navigationTitle(L10n.tr("meeting.prepare.nav_title"))
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(activeAudioWork != nil)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.tr("common.close")) {
                        controller.playback.stop()
                        saveContextOnly()
                        didSaveOnClose = true
                        dismiss()
                    }
                    .disabled(activeAudioWork != nil)
                    .accessibilityIdentifier("vokel.prepare.closeButton")
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    controller.playback.stop()
                    saveContextOnly()
                    didSaveOnClose = true
                    if canGenerateReport {
                        if record?.meetingReport != nil {
                            showingRegenerateConfirm = true
                        } else {
                            dismiss()
                            onStartReport()
                        }
                    } else {
                        dismiss()
                    }
                } label: {
                    Label(
                        canGenerateReport
                            ? L10n.tr("meeting.prepare.save_and_generate")
                            : L10n.tr("common.save"),
                        systemImage: canGenerateReport ? "sparkles" : "checkmark"
                    )
                    .font(.headline)
                    .foregroundStyle(activeAudioWork == nil ? DesignTokens.Colors.accentOnSolid : DesignTokens.Colors.inkSecondary)
                    .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch)
                }
                .buttonStyle(.borderedProminent)
                .disabled(activeAudioWork != nil)
                .accessibilityIdentifier("vokel.prepare.submitButton")
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.md)
                .background(DesignTokens.Colors.background)
            }
            .confirmationDialog(
                L10n.tr("detail.regenerate.title"),
                isPresented: $showingRegenerateConfirm,
                titleVisibility: .visible
            ) {
                Button(L10n.tr("detail.regenerate.action")) {
                    dismiss()
                    onStartReport()
                }
                Button(L10n.tr("common.cancel"), role: .cancel) {}
            } message: {
                Text(L10n.tr("detail.regenerate.message"))
            }
            .alert(
                L10n.tr("diarization.rename.title"),
                isPresented: Binding(
                    get: { editingSpeakerID != nil },
                    set: { if !$0 { editingSpeakerID = nil } }
                )
            ) {
                TextField(L10n.tr("diarization.rename.placeholder"), text: $speakerNameDraft)
                Button(L10n.tr("common.save")) {
                    if let spkID = editingSpeakerID {
                        // Persist unsaved participant draft BEFORE assigning so newly typed names are never wiped.
                        saveContextOnly()
                        controller.history.assignSpeakerName(recordID: recordID, speakerID: spkID, name: speakerNameDraft)
                        syncParticipantsFromRecord()
                    }
                    editingSpeakerID = nil
                }
                Button(L10n.tr("common.cancel"), role: .cancel) {
                    editingSpeakerID = nil
                }
            }
            .onAppear {
                didSaveOnClose = false
                if let rec = record {
                    participantsInput = (rec.participants ?? []).joined(separator: ", ")
                    vocabularyInput = (rec.meetingVocabulary ?? []).joined(separator: ", ")
                    reportTemplate = rec.reportTemplate ?? .auto
                }
            }
            .onDisappear {
                controller.playback.stop()
                if !didSaveOnClose && activeAudioWork == nil {
                    saveContextOnly()
                }
            }
        }
    }

    @ViewBuilder
    private func speakerProfileRow(profile: MeetingSpeakerProfile, audioFilename: String) -> some View {
        let playButton = Button {
            controller.playback.playPreviewClip(
                filename: audioFilename,
                from: profile.sampleStartSeconds,
                endAt: profile.sampleEndSeconds
            )
        } label: {
            Image(systemName: "play.circle.fill")
                .font(.title2)
                .foregroundStyle(DesignTokens.Colors.accent)
                .frame(width: DesignTokens.Target.touch, height: DesignTokens.Target.touch)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.tr("diarization.a11y.play_sample", profile.resolvedLabel))

        let identityText = VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Text(profile.resolvedLabel)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Text("\(DurationFormatter.compact(profile.speakingSeconds)) · \(DurationFormatter.clock(profile.sampleStartSeconds))")
                .font(.caption)
                .fontDesign(.monospaced)
                .foregroundStyle(DesignTokens.Colors.inkSecondary)
        }

        let assignMenu = Menu {
            ForEach(parsedParticipants, id: \.self) { participant in
                Button(participant) {
                    saveContextOnly()
                    controller.history.assignSpeakerName(recordID: recordID, speakerID: profile.id, name: participant)
                    syncParticipantsFromRecord()
                }
            }
            if !parsedParticipants.isEmpty {
                Divider()
            }
            Button {
                speakerNameDraft = profile.displayName ?? ""
                editingSpeakerID = profile.id
            } label: {
                Label(L10n.tr("diarization.rename.custom"), systemImage: "pencil")
            }
            if profile.displayName != nil {
                Button(role: .destructive) {
                    saveContextOnly()
                    controller.history.assignSpeakerName(recordID: recordID, speakerID: profile.id, name: nil)
                    syncParticipantsFromRecord()
                } label: {
                    Label(L10n.tr("diarization.rename.clear"), systemImage: "xmark")
                }
            }
        } label: {
            Text(profile.displayName == nil ? L10n.tr("diarization.assign_name") : L10n.tr("common.rename"))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(DesignTokens.Colors.accentTeal)
                .padding(.horizontal, DesignTokens.Spacing.sm)
                .frame(minHeight: DesignTokens.Target.touch)
        }

        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    playButton
                    identityText
                }
                assignMenu
            }
            .padding(.vertical, DesignTokens.Spacing.xs)
        } else {
            HStack(spacing: DesignTokens.Spacing.sm) {
                playButton
                identityText
                Spacer(minLength: 0)
                assignMenu
            }
        }
    }

    private func saveContextOnly() {
        controller.history.updateMeetingContext(
            id: recordID,
            participants: parsedParticipants,
            vocabulary: MeetingController.splitCommaTerms(vocabularyInput, maxCount: 100),
            template: reportTemplate
        )
    }

    private func syncParticipantsFromRecord() {
        if let updated = controller.history.record(for: recordID)?.participants {
            participantsInput = updated.joined(separator: ", ")
        }
    }
}
