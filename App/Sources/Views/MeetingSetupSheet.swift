import SwiftUI

struct MeetingSetupSheet: View {
    @Bindable var meetingController: MeetingController
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var participantsInput = ""
    @State private var vocabularyInput = ""
    @State private var reportTemplate: MeetingReportTemplate = .auto
    @State private var language: DictationLanguage
    @State private var candidateLanguages: [DictationLanguage]
    @State private var generateReport: Bool
    @State private var saveAudio: Bool
    @State private var isStarting = false

    init(meetingController: MeetingController) {
        self.meetingController = meetingController
        _language = State(initialValue: meetingController.preferredLanguage)
        _candidateLanguages = State(initialValue: meetingController.meetingCandidateLanguages)
        _generateReport = State(initialValue: meetingController.generateReportByDefault)
        _saveAudio = State(initialValue: meetingController.saveAudioByDefault)
    }

    private var reportAvailability: ContextRefinerAvailability {
        meetingController.reportAvailability(for: language)
    }

    private func toggleCandidate(_ lang: DictationLanguage) {
        if let idx = candidateLanguages.firstIndex(of: lang) {
            guard candidateLanguages.count > 2 else { return }
            candidateLanguages.remove(at: idx)
        } else {
            candidateLanguages.append(lang)
        }
    }

    @ViewBuilder
    private func candidateLanguageChip(_ lang: DictationLanguage) -> some View {
        let isSelected = candidateLanguages.contains(lang)
        let fg: Color = isSelected ? DesignTokens.Colors.accentTeal : DesignTokens.Colors.inkSecondary
        let fill: Color = isSelected
            ? DesignTokens.Colors.accentTeal.opacity(DesignTokens.Opacity.subtleFill)
            : DesignTokens.Colors.surfaceSecondary
        let stroke: Color = isSelected
            ? DesignTokens.Colors.accentTeal.opacity(DesignTokens.Opacity.borderAccent)
            : DesignTokens.Colors.border
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)

        Button {
            toggleCandidate(lang)
        } label: {
            HStack(spacing: DesignTokens.Spacing.xs) {
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption2.weight(.bold))
                }
                Text(lang.shortLabel)
                    .font(.subheadline.weight(.semibold))
                    .fontDesign(.monospaced)
            }
            .foregroundStyle(fg)
            .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch)
            .background(fill, in: shape)
            .overlay(shape.stroke(stroke, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(lang.displayName)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(L10n.tr("meeting.setup.title_placeholder"), text: $title)
                        .textInputAutocapitalization(.sentences)

                    Picker(L10n.tr("meeting.setup.spoken_language"), selection: $language) {
                        ForEach(DictationLanguage.meetingLanguages) { lang in
                            Text(lang == .auto ? L10n.tr("meeting.setup.multilingual_auto") : lang.displayName)
                                .tag(lang)
                        }
                    }

                    if language == .auto {
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                            Text(L10n.tr("meeting.setup.multilingual_candidates"))
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(DesignTokens.Colors.inkSecondary)

                            LazyVGrid(
                                columns: [GridItem(.adaptive(minimum: 68), spacing: DesignTokens.Spacing.sm)],
                                spacing: DesignTokens.Spacing.sm
                            ) {
                                ForEach(DictationLanguage.concreteLanguages) { lang in
                                    candidateLanguageChip(lang)
                                }
                            }
                        }
                        .padding(.vertical, DesignTokens.Spacing.xs)
                    }
                } header: {
                    Text(L10n.tr("meeting.setup.section_meeting"))
                } footer: {
                    if language == .auto {
                        Text(L10n.tr("meeting.setup.multilingual_footer"))
                    }
                }
                .listRowBackground(DesignTokens.Colors.surface)
                .listRowSeparatorTint(DesignTokens.Colors.border)

                Section {
                    Toggle(L10n.tr("meeting.setup.toggle_report"), isOn: $generateReport)
                        .disabled(!reportAvailability.isAvailable)

                    if generateReport && reportAvailability.isAvailable {
                        Picker(L10n.tr("meeting.setup.template_label"), selection: $reportTemplate) {
                            ForEach(MeetingReportTemplate.allCases) { tpl in
                                Text(tpl.label).tag(tpl)
                            }
                        }
                    }

                    Toggle(L10n.tr("meeting.setup.toggle_audio"), isOn: $saveAudio)
                } header: {
                    Text(L10n.tr("meeting.setup.section_options"))
                } footer: {
                    switch reportAvailability {
                    case .available:
                        Text(L10n.tr("meeting.setup.footer_available"))
                    case .unavailable(let reason):
                        Text(L10n.tr("meeting.setup.footer_unavailable", reason))
                    }
                }
                .listRowBackground(DesignTokens.Colors.surface)
                .listRowSeparatorTint(DesignTokens.Colors.border)

                Section {
                    TextField(L10n.tr("meeting.context.participants_placeholder"), text: $participantsInput)
                        .textInputAutocapitalization(.words)
                        .accessibilityIdentifier("vokel.meetingSetup.participants")

                    TextField(L10n.tr("meeting.context.vocabulary_placeholder"), text: $vocabularyInput)
                        .textInputAutocapitalization(.words)
                        .accessibilityIdentifier("vokel.meetingSetup.vocabulary")
                } header: {
                    Text(L10n.tr("meeting.context.section_title"))
                } footer: {
                    Text(L10n.tr("meeting.context.footer"))
                }
                .listRowBackground(DesignTokens.Colors.surface)
                .listRowSeparatorTint(DesignTokens.Colors.border)

                Section {
                    Label(
                        L10n.tr("meeting.setup.consent_notice"),
                        systemImage: "person.2.wave.2"
                    )
                    .font(.footnote)
                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
                }
                .listRowBackground(DesignTokens.Colors.surface)

                if let error = meetingController.errorMessage {
                    Section {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(DesignTokens.Colors.recordingText)
                    }
                    .listRowBackground(DesignTokens.Colors.surface)
                }
            }
            .scrollContentBackground(.hidden)
            .background(DesignTokens.Colors.background.ignoresSafeArea())
            .navigationTitle(L10n.tr("meeting.setup.nav_title"))
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isStarting)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.tr("common.cancel")) {
                        dismiss()
                    }
                    .disabled(isStarting)
                    .accessibilityIdentifier("vokel.meetingSetup.cancel")
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    guard !isStarting else { return }
                    isStarting = true
                    let wantsReport = generateReport && reportAvailability.isAvailable
                    Task {
                        let started = await meetingController.startMeeting(
                            title: title,
                            language: language,
                            candidateLanguages: candidateLanguages,
                            generateReport: wantsReport,
                            saveAudio: saveAudio,
                            participants: MeetingController.splitCommaTerms(participantsInput),
                            meetingVocabulary: MeetingController.splitCommaTerms(vocabularyInput),
                            reportTemplate: reportTemplate
                        )
                        isStarting = false
                        if started {
                            dismiss()
                        }
                    }
                } label: {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        if isStarting {
                            ProgressView()
                                .tint(DesignTokens.Colors.accentOnSolid)
                        } else {
                            Image(systemName: "record.circle.fill")
                        }
                        Text(L10n.tr("meeting.setup.start_button"))
                            .font(.headline)
                    }
                    .foregroundStyle(DesignTokens.Colors.accentOnSolid)
                    .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isStarting)
                .accessibilityIdentifier("vokel.meetingSetup.start")
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.md)
                .background(DesignTokens.Colors.background)
            }
        }
    }
}
