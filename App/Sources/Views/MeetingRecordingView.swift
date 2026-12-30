import SwiftUI

struct MeetingRecordingView: View {
    @Bindable var meetingController: MeetingController
    let onMeetingSaved: (UUID) -> Void

    @State private var confirmFinish = false
    @State private var confirmAbandon = false
    @State private var autoScrollToBottom = true

    private var displayTitle: String {
        meetingController.sessionTitle.isEmpty ? L10n.tr("meeting.active.default_title") : meetingController.sessionTitle
    }

    var body: some View {
        NavigationStack {
            ZStack {
                DesignTokens.Colors.background.ignoresSafeArea()

                VStack(spacing: DesignTokens.Spacing.lg) {
                    statusHeader

                    if case .interrupted(let date) = meetingController.phase {
                        interruptedBanner(since: date)
                    }

                    if let warning = meetingController.captureWarningMessage {
                        captureWarningBanner(warning)
                    }

                    liveTranscriptArea
                        .layoutPriority(1)

                    meetingControlsDock
                }
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.md)
                .frame(maxWidth: DesignTokens.Target.readableMaxWidth)
            }
            .navigationTitle(displayTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        Image(systemName: meetingPhaseIcon)
                            .imageScale(.small)
                        Text(meetingPhaseLabel)
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(meetingPhaseColor)
                    .fixedSize()
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button(role: .destructive) {
                            confirmAbandon = true
                        } label: {
                            Label(L10n.tr("meeting.active.abandon_menu"), systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .disabled(meetingController.phase == .finalizing || meetingController.phase == .starting)
                    .accessibilityLabel(L10n.tr("meeting.active.a11y.options"))
                }
            }
            .confirmationDialog(
                L10n.tr("meeting.active.finish_title"),
                isPresented: $confirmFinish,
                titleVisibility: .visible
            ) {
                Button(L10n.tr("meeting.active.finish_action")) {
                    Task {
                        if let recordID = await meetingController.finishMeeting() {
                            onMeetingSaved(recordID)
                        }
                    }
                }
                Button(L10n.tr("common.continue"), role: .cancel) {}
            } message: {
                Text(meetingController.sessionGenerateReport
                     ? L10n.tr("meeting.active.finish_msg_report")
                     : L10n.tr("meeting.active.finish_msg_plain"))
            }
            .confirmationDialog(
                L10n.tr("meeting.active.abandon_title"),
                isPresented: $confirmAbandon,
                titleVisibility: .visible
            ) {
                Button(L10n.tr("meeting.active.abandon_action"), role: .destructive) {
                    Task { await meetingController.abandonMeeting() }
                }
                Button(L10n.tr("common.cancel"), role: .cancel) {}
            } message: {
                Text(L10n.tr("meeting.active.abandon_message"))
            }
        }
        .interactiveDismissDisabled()
    }

    // MARK: - Timer & Waveform Header

    private var statusHeader: some View {
        VStack(spacing: DesignTokens.Spacing.sm) {
            Text(DurationFormatter.clock(meetingController.elapsedSeconds))
                .font(.largeTitle.weight(.semibold).monospacedDigit())
                .fontDesign(.monospaced)
                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                .accessibilityLabel(L10n.tr("meeting.active.a11y.duration"))

            WaveformView(
                phase: waveformPhase,
                levels: meetingController.audioLevels,
                elapsed: meetingController.elapsedSeconds,
                showsElapsedLabel: false
            )

            HStack(spacing: DesignTokens.Spacing.sm) {
                if meetingController.sessionLanguage == .auto {
                    if let detected = meetingController.liveDetectedLanguage {
                        Text(L10n.tr("meeting.active.multilingual_live", detected.uppercased()))
                            .foregroundStyle(DesignTokens.Colors.accentTeal)
                    } else {
                        Text(meetingController.sessionCandidateLanguages.map(\.shortLabel).joined(separator: " / "))
                            .foregroundStyle(DesignTokens.Colors.accentTeal)
                    }
                } else {
                    Text(DictationLanguage.displayName(forCode: meetingController.sessionLanguage.rawValue))
                }
                Text("·")
                Text(meetingController.markers.isEmpty
                     ? L10n.tr("meeting.active.runs_locked")
                     : (meetingController.markers.count == 1
                        ? L10n.tr("detail.markers.one")
                        : L10n.tr("detail.markers.many", meetingController.markers.count)))
            }
            .font(.footnote)
            .foregroundStyle(DesignTokens.Colors.inkSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, DesignTokens.Spacing.sm)
    }

    private func captureWarningBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(DesignTokens.Colors.warning)
            Text(message)
                .font(.footnote)
                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(DesignTokens.Spacing.md)
        .background(
            DesignTokens.Colors.warning.opacity(DesignTokens.Opacity.subtleFill),
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                .stroke(DesignTokens.Colors.warning.opacity(DesignTokens.Opacity.borderAccent), lineWidth: 1)
        )
    }

    private func interruptedBanner(since date: Date) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: "phone.down.circle.fill")
                    .foregroundStyle(DesignTokens.Colors.recording)
                Text(L10n.tr("meeting.active.interrupted_banner", date.formatted(date: .omitted, time: .shortened)))
                    .font(.footnote)
                    .foregroundStyle(DesignTokens.Colors.inkPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                Task { await meetingController.resumeMeeting() }
            } label: {
                Label(L10n.tr("meeting.active.resume_recording"), systemImage: "mic.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.accentOnSolid)
                    .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(DesignTokens.Spacing.md)
        .background(DesignTokens.Colors.recording.opacity(DesignTokens.Opacity.subtleFill),
                    in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                .stroke(DesignTokens.Colors.recording.opacity(DesignTokens.Opacity.borderError), lineWidth: 1)
        )
    }

    // MARK: - Timestamped Live Transcript Stream (LazyVStack)

    private var liveTranscriptArea: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                        if meetingController.segments.isEmpty && meetingController.livePartialText.isEmpty {
                            Text(L10n.tr("meeting.active.live_placeholder"))
                                .font(.body)
                                .foregroundStyle(DesignTokens.Colors.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            ForEach(meetingController.segments) { segment in
                                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                                    HStack(spacing: DesignTokens.Spacing.xs) {
                                        Text(DurationFormatter.clock(segment.timestamp))
                                        if meetingController.sessionLanguage == .auto,
                                           let code = segment.languageCode?.uppercased(), !code.isEmpty {
                                            Text("· \(code)")
                                        }
                                    }
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .fontDesign(.monospaced)
                                    .foregroundStyle(DesignTokens.Colors.accentTeal)
                                    Text(segment.text)
                                        .font(.body)
                                        .foregroundStyle(DesignTokens.Colors.inkPrimary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }

                            if !meetingController.livePartialText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Text(meetingController.livePartialText)
                                    .font(.body)
                                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Color.clear.frame(height: 1).id("meetingBottom")
                    }
                    .padding(DesignTokens.Spacing.lg)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .simultaneousGesture(
                    DragGesture().onChanged { _ in
                        autoScrollToBottom = false
                    }
                )
                .onChange(of: meetingController.segments.count) { _, _ in
                    if autoScrollToBottom {
                        proxy.scrollTo("meetingBottom", anchor: .bottom)
                    }
                }
                .onChange(of: meetingController.livePartialText) { _, _ in
                    if autoScrollToBottom {
                        proxy.scrollTo("meetingBottom", anchor: .bottom)
                    }
                }

                if !autoScrollToBottom {
                    Button {
                        autoScrollToBottom = true
                        proxy.scrollTo("meetingBottom", anchor: .bottom)
                    } label: {
                        Label(L10n.tr("meeting.active.back_to_live"), systemImage: "arrow.down")
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, DesignTokens.Spacing.md)
                            .frame(minHeight: DesignTokens.Target.touch)
                    }
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(DesignTokens.Colors.accentOnSolid)
                    .padding(DesignTokens.Spacing.md)
                }
            }
        }
        .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.large, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.large, style: .continuous)
                .stroke(DesignTokens.Colors.border, lineWidth: 1)
        )
    }

    // MARK: - Bottom Meeting Controls

    private var meetingControlsDock: some View {
        VStack(spacing: DesignTokens.Spacing.md) {
            AdaptiveRow(spacing: DesignTokens.Spacing.sm) {
                Button {
                    meetingController.addMarker()
                } label: {
                    Label(L10n.tr("meeting.active.add_marker"), systemImage: "flag.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch)
                }
                .buttonStyle(.bordered)
                .disabled(meetingController.phase == .finalizing || meetingController.phase == .starting)

                Button {
                    Task {
                        if meetingController.phase == .recording {
                            await meetingController.pauseMeeting()
                        } else {
                            await meetingController.resumeMeeting()
                        }
                    }
                } label: {
                    Label(
                        meetingController.phase == .recording ? L10n.tr("meeting.active.pause") : L10n.tr("meeting.active.resume"),
                        systemImage: meetingController.phase == .recording ? "pause.fill" : "play.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch)
                }
                .buttonStyle(.bordered)
                .disabled(meetingController.phase == .finalizing || meetingController.phase == .starting)
            }

            Button {
                confirmFinish = true
            } label: {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    if meetingController.phase == .finalizing {
                        ProgressView()
                            .tint(DesignTokens.Colors.recordingOnSolid)
                        Text(L10n.tr("meeting.active.saving"))
                    } else if meetingController.phase == .starting {
                        ProgressView()
                            .tint(DesignTokens.Colors.recordingOnSolid)
                        Text(L10n.tr("meeting.phase.starting"))
                    } else {
                        Image(systemName: "stop.fill")
                        Text(L10n.tr("meeting.active.finish_button"))
                    }
                }
                .font(.headline)
                .foregroundStyle(DesignTokens.Colors.recordingOnSolid)
                .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch + DesignTokens.Spacing.sm)
            }
            .buttonStyle(.borderedProminent)
            .tint(DesignTokens.Colors.recording)
            .disabled(meetingController.phase == .finalizing || meetingController.phase == .starting)
        }
    }

    private var waveformPhase: DictationPhase {
        switch meetingController.phase {
        case .starting: return .starting
        case .recording: return .recording
        case .finalizing: return .transcribing
        case .paused, .interrupted, .idle: return .idle
        }
    }

    private var meetingPhaseIcon: String {
        switch meetingController.phase {
        case .starting: return "arrow.trianglehead.2.clockwise"
        case .recording: return "record.circle.fill"
        case .paused: return "pause.circle.fill"
        case .interrupted: return "exclamationmark.triangle.fill"
        case .finalizing: return "arrow.trianglehead.2.clockwise"
        case .idle: return "checkmark.circle"
        }
    }

    private var meetingPhaseLabel: String {
        switch meetingController.phase {
        case .starting: return L10n.tr("meeting.phase.starting")
        case .recording: return L10n.tr("meeting.phase.recording")
        case .paused: return L10n.tr("meeting.phase.paused")
        case .interrupted: return L10n.tr("meeting.phase.interrupted")
        case .finalizing: return L10n.tr("meeting.phase.finalizing")
        case .idle: return L10n.tr("meeting.phase.ready")
        }
    }

    private var meetingPhaseColor: Color {
        switch meetingController.phase {
        case .starting: return DesignTokens.Colors.accentTeal
        case .recording: return DesignTokens.Colors.recordingText
        case .paused: return DesignTokens.Colors.accent
        case .interrupted: return DesignTokens.Colors.recordingText
        case .finalizing: return DesignTokens.Colors.accentTeal
        case .idle: return DesignTokens.Colors.success
        }
    }
}
