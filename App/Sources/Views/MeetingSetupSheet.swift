import SwiftUI

struct MeetingSetupSheet: View {
    @Bindable var meetingController: MeetingController
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var language: DictationLanguage
    @State private var generateReport: Bool
    @State private var saveAudio: Bool
    @State private var isStarting = false

    init(meetingController: MeetingController) {
        self.meetingController = meetingController
        _language = State(initialValue: meetingController.preferredLanguage)
        _generateReport = State(initialValue: meetingController.generateReportByDefault)
        _saveAudio = State(initialValue: meetingController.saveAudioByDefault)
    }

    private var reportAvailability: ContextRefinerAvailability {
        meetingController.reportAvailability(for: language)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(L10n.tr("meeting.setup.section_meeting")) {
                    TextField(L10n.tr("meeting.setup.title_placeholder"), text: $title)
                        .textInputAutocapitalization(.sentences)

                    Picker(L10n.tr("meeting.setup.spoken_language"), selection: $language) {
                        ForEach(DictationLanguage.meetingLanguages) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                }
                .listRowBackground(DesignTokens.Colors.surface)
                .listRowSeparatorTint(DesignTokens.Colors.border)

                Section {
                    Toggle(L10n.tr("meeting.setup.toggle_report"), isOn: $generateReport)
                        .disabled(!reportAvailability.isAvailable)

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
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.tr("common.cancel")) {
                        dismiss()
                    }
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
                            generateReport: wantsReport,
                            saveAudio: saveAudio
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
