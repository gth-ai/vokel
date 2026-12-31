import SwiftUI

private enum DetailPane: String, Identifiable {
    case report
    case transcript
    case translation

    var id: String { rawValue }

    var label: String {
        switch self {
        case .report: return L10n.tr("detail.pane.report")
        case .transcript: return L10n.tr("detail.pane.transcript")
        case .translation: return L10n.tr("detail.pane.translation")
        }
    }
}

struct RecordDetailView: View {
    let recordID: UUID
    @Bindable var controller: DictationController
    @Bindable var meetingController: MeetingController
    let onResumeInDictate: (DictationRecord) -> Void
    let onDeleted: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var activePane: DetailPane = .transcript
    @State private var hasInitializedPane = false
    @State private var copiedMessage: String?
    @State private var showingRenameAlert = false
    @State private var renameDraft = ""
    @State private var showingRegenerateConfirm = false
    @State private var showingDeleteConfirm = false
    @State private var showingTechnicalInfo = false

    private var record: DictationRecord? {
        controller.history.record(for: recordID)
    }

    private var availablePanes: [DetailPane] {
        guard let record else { return [.transcript] }
        var panes: [DetailPane] = []
        if record.kind == .meeting
            || record.meetingReport != nil
            || record.reportStatus == .generating
            || record.reportStatus == .partial
            || record.reportStatus == .failed {
            panes.append(.report)
        }
        panes.append(.transcript)
        if let translated = record.translatedText, !translated.isEmpty {
            panes.append(.translation)
        }
        return panes
    }

    var body: some View {
        Group {
            if let record {
                detailBody(for: record)
                    .onAppear {
                        initializePaneIfNeeded(for: record)
                        if let filename = record.audioFilename {
                            controller.playback.prepareIfNeeded(filename: filename)
                        }
                    }
                    .onChange(of: recordID) { _, _ in
                        hasInitializedPane = false
                        if let updated = self.record {
                            initializePaneIfNeeded(for: updated)
                            if let filename = updated.audioFilename {
                                controller.playback.prepareIfNeeded(filename: filename)
                            }
                        }
                    }
                    .onChange(of: record.audioFilename) { _, newFilename in
                        if let newFilename {
                            controller.playback.prepareIfNeeded(filename: newFilename)
                        }
                    }
            } else {
                ContentUnavailableView(
                    L10n.tr("detail.not_found.title"),
                    systemImage: "doc.text",
                    description: Text(L10n.tr("detail.not_found.body"))
                )
            }
        }
        .background(DesignTokens.Colors.background.ignoresSafeArea())
    }

    private func initializePaneIfNeeded(for record: DictationRecord) {
        guard !hasInitializedPane else { return }
        hasInitializedPane = true
        if record.kind == .meeting && (record.meetingReport != nil || record.reportStatus == .generating || record.reportStatus == .partial) {
            activePane = .report
        } else {
            activePane = .transcript
        }
    }

    @ViewBuilder
    private func detailBody(for record: DictationRecord) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                headerSection(for: record)

                if controller.lastImportedRecordID == record.id {
                    importedBanner(for: record)
                }

                if let copiedMessage {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(DesignTokens.Colors.success)
                        Text(copiedMessage)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(DesignTokens.Colors.inkPrimary)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, DesignTokens.Spacing.md)
                    .padding(.vertical, DesignTokens.Spacing.sm)
                    .background(DesignTokens.Colors.success.opacity(DesignTokens.Opacity.subtleFill),
                                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
                }

                if availablePanes.count > 1 {
                    panePicker
                }

                switch activePane {
                case .report:
                    reportPane(for: record)
                case .transcript:
                    transcriptPane(for: record)
                case .translation:
                    translationPane(for: record)
                }
            }
            .padding(DesignTokens.Spacing.lg)
            .frame(maxWidth: DesignTokens.Target.readableMaxWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom) {
            if let filename = record.audioFilename {
                AudioPlayerBar(
                    filename: filename,
                    fallbackDuration: record.audioDurationSeconds,
                    playback: controller.playback
                )
            }
        }
        .navigationTitle(record.kind == .meeting ? L10n.tr("detail.nav.meeting") : L10n.tr("detail.nav.dictation"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    copyActivePane(for: record)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .accessibilityLabel(L10n.tr("detail.a11y.copy_active"))

                Menu {
                    if !meetingController.encodingAudioRecordIDs.contains(record.id) {
                        ShareLink(
                            item: VokelPackageExportItem(record: record),
                            preview: SharePreview(VokelTransferService.suggestedFilename(for: record))
                        ) {
                            Label(L10n.tr("transfer.export_package"), systemImage: "ipad.and.iphone")
                        }
                        Divider()
                    }
                    ShareLink(item: activeShareText(for: record)) {
                        Label(L10n.tr("dictate.action.share_text"), systemImage: "text.alignleft")
                    }
                    ShareLink(
                        item: MarkdownExportItem(record: record),
                        preview: SharePreview(MeetingMarkdownExporter.suggestedFilename(for: record))
                    ) {
                        Label(L10n.tr("detail.export.markdown"), systemImage: "doc.plaintext")
                    }
                    if let filename = record.audioFilename {
                        ShareLink(item: AudioStorage.fileURL(for: filename)) {
                            Label(L10n.tr("dictate.action.export_audio"), systemImage: "waveform")
                        }
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel(L10n.tr("detail.a11y.share_export"))

                Menu {
                    let speakID = activeSpeakSourceID(for: record)
                    let isSpeakingPane = controller.speechReadout.isSpeaking(sourceID: speakID)
                    Button {
                        toggleSpeakActivePane(for: record)
                    } label: {
                        Label(
                            isSpeakingPane ? L10n.tr("speech.action.stop") : L10n.tr("speech.action.speak_active"),
                            systemImage: isSpeakingPane ? "stop.fill" : "speaker.wave.2"
                        )
                    }

                    Divider()

                    Button {
                        renameDraft = record.title ?? ""
                        showingRenameAlert = true
                    } label: {
                        Label(L10n.tr("common.rename"), systemImage: "pencil")
                    }

                    if record.kind == .dictation {
                        Button {
                            onResumeInDictate(record)
                        } label: {
                            Label(L10n.tr("history.context.resume"), systemImage: "waveform")
                        }
                    }

                    if record.meetingReport != nil {
                        Button {
                            showingRegenerateConfirm = true
                        } label: {
                            Label(L10n.tr("detail.menu.regenerate_report"), systemImage: "sparkles")
                        }
                    } else if meetingController.reportProgress[record.id] == nil
                                && !record.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button {
                            activePane = .report
                            meetingController.startReportGeneration(for: record.id)
                        } label: {
                            Label(L10n.tr("detail.menu.generate_report"), systemImage: "sparkles")
                        }
                    }

                    Button {
                        showingTechnicalInfo = true
                    } label: {
                        Label(L10n.tr("detail.menu.tech_info"), systemImage: "info.circle")
                    }

                    Divider()

                    Button(role: .destructive) {
                        showingDeleteConfirm = true
                    } label: {
                        Label(L10n.tr("common.delete"), systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel(L10n.tr("common.more_options"))
            }
        }
        .alert(L10n.tr("common.rename"), isPresented: $showingRenameAlert) {
            TextField(L10n.tr("common.title_placeholder"), text: $renameDraft)
            Button(L10n.tr("common.save")) {
                controller.history.rename(id: record.id, title: renameDraft)
            }
            Button(L10n.tr("common.cancel"), role: .cancel) {}
        }
        .confirmationDialog(
            L10n.tr("detail.regenerate.title"),
            isPresented: $showingRegenerateConfirm,
            titleVisibility: .visible
        ) {
            Button(L10n.tr("detail.regenerate.action")) {
                activePane = .report
                meetingController.startReportGeneration(for: record.id)
            }
            Button(L10n.tr("common.cancel"), role: .cancel) {}
        } message: {
            Text(L10n.tr("detail.regenerate.message"))
        }
        .confirmationDialog(
            L10n.tr("history.delete.title"),
            isPresented: $showingDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button(L10n.tr("common.delete"), role: .destructive) {
                if controller.playback.isPlaying(record.audioFilename) {
                    controller.playback.stop()
                }
                controller.speechReadout.stop()
                meetingController.cancelReportGeneration(for: record.id)
                controller.history.delete(id: record.id)
                KeyboardSessionServer.shared.clearSharedLastText()
                if controller.activeRecordID == record.id {
                    controller.startNewDictationSession()
                }
                controller.refreshSavedAudioStorage()
                onDeleted()
            }
            Button(L10n.tr("common.cancel"), role: .cancel) {}
        } message: {
            Text(L10n.tr("detail.delete.message"))
        }
        .sheet(isPresented: $showingTechnicalInfo) {
            NavigationStack {
                List {
                    Section {
                        LabeledContent(L10n.tr("detail.info.type"), value: record.kind == .meeting ? L10n.tr("detail.nav.meeting") : L10n.tr("detail.nav.dictation"))
                        LabeledContent(L10n.tr("detail.info.engine"), value: record.engineUsed)
                        LabeledContent(L10n.tr("detail.info.source_lang"), value: DictationLanguage.displayName(forCode: record.languageCode))
                        if let target = record.targetLanguageCode {
                            LabeledContent(L10n.tr("detail.info.target_lang"), value: DictationLanguage.displayName(forCode: target))
                        }
                        LabeledContent(L10n.tr("detail.info.audio_duration"), value: record.formattedDuration)
                        LabeledContent(L10n.tr("detail.info.processing_time"), value: L10n.tr("detail.info.processing_seconds", record.processingSeconds))
                        LabeledContent(L10n.tr("detail.info.audio_file"), value: record.audioFilename != nil ? L10n.tr("detail.info.audio_saved") : L10n.tr("detail.info.audio_not_saved"))
                    }
                    .listRowBackground(DesignTokens.Colors.surface)
                    .listRowSeparatorTint(DesignTokens.Colors.border)
                }
                .scrollContentBackground(.hidden)
                .background(DesignTokens.Colors.background.ignoresSafeArea())
                .navigationTitle(L10n.tr("detail.info.title"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L10n.tr("common.close")) { showingTechnicalInfo = false }
                    }
                }
            }
            .presentationDetents([.medium])
        }
    }

    // MARK: - Header & Adaptive Section Switcher

    @ViewBuilder
    private func importedBanner(for record: DictationRecord) -> some View {
        let hasText = !record.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let canOfferReport = record.kind == .meeting
            && hasText
            && record.meetingReport == nil
            && meetingController.reportProgress[record.id] == nil
            && meetingController.reportAvailability(for: DictationLanguage(rawValue: record.languageCode) ?? .fr).isAvailable

        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(DesignTokens.Colors.success)
                Text(L10n.tr("transfer.detail.imported_banner"))
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(DesignTokens.Colors.inkPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button {
                    controller.lastImportedRecordID = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.inkSecondary)
                        .frame(width: DesignTokens.Target.touch, height: DesignTokens.Target.touch)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.tr("common.close"))
            }

            if canOfferReport {
                Button {
                    controller.lastImportedRecordID = nil
                    activePane = .report
                    meetingController.startReportGeneration(for: record.id)
                } label: {
                    Label(L10n.tr("report.generate_local"), systemImage: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.accentOnSolid)
                        .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("vokel.detail.importedGenerateReport")
            }
        }
        .padding(DesignTokens.Spacing.md)
        .background(
            DesignTokens.Colors.surface,
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                .stroke(DesignTokens.Colors.accentTeal.opacity(DesignTokens.Opacity.borderAccent), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vokel.detail.importedBanner")
    }

    private func headerSection(for record: DictationRecord) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Text(record.displayTitle)
                .font(.title2.weight(.semibold))
                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                .fixedSize(horizontal: false, vertical: true)

            Text(headerSubtitle(for: record))
                .font(.caption)
                .fontDesign(.monospaced)
                .foregroundStyle(DesignTokens.Colors.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func headerSubtitle(for record: DictationRecord) -> String {
        var parts: [String] = [
            record.createdAt.formatted(date: .abbreviated, time: .shortened),
            record.formattedDuration
        ]
        if let target = record.targetLanguageCode {
            parts.append("\(record.languageCode.uppercased()) → \(target.uppercased())")
        } else {
            parts.append(DictationLanguage.displayName(forCode: record.languageCode))
        }
        if let count = record.markers?.count, count > 0 {
            parts.append(count == 1 ? L10n.tr("detail.markers.one") : L10n.tr("detail.markers.many", count))
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var panePicker: some View {
        let picker = Picker(L10n.tr("detail.pane.section"), selection: $activePane) {
            ForEach(availablePanes) { pane in
                Text(pane.label).tag(pane)
            }
        }
        .accessibilityIdentifier("vokel.detail.panePicker")

        if dynamicTypeSize.isAccessibilitySize {
            picker
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, DesignTokens.Spacing.md)
                .frame(minHeight: DesignTokens.Target.touch)
                .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous).stroke(DesignTokens.Colors.border, lineWidth: 1))
        } else {
            picker.pickerStyle(.segmented)
        }
    }

    // MARK: - Meeting Report Pane

    @ViewBuilder
    private func reportPane(for record: DictationRecord) -> some View {
        if let progress = meetingController.reportProgress[record.id] {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    ProgressView()
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                        Text(L10n.tr("report.generating.title"))
                            .font(.headline)
                            .foregroundStyle(DesignTokens.Colors.inkPrimary)
                        Text(progress.total > 1
                             ? L10n.tr("report.generating.chunk", progress.current, progress.total)
                             : L10n.tr("report.generating.single"))
                            .font(.footnote)
                            .foregroundStyle(DesignTokens.Colors.inkSecondary)
                    }
                }

                if progress.total > 1 {
                    ProgressView(value: Double(progress.current), total: Double(progress.total))
                        .tint(DesignTokens.Colors.accentTeal)
                }

                Text(L10n.tr("report.generating.note"))
                    .font(.footnote)
                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                AdaptiveRow(spacing: DesignTokens.Spacing.sm) {
                    Button(L10n.tr("report.generating.view_transcript")) {
                        activePane = .transcript
                    }
                    .buttonStyle(.bordered)
                    .frame(minHeight: DesignTokens.Target.touch)

                    Button(L10n.tr("common.cancel"), role: .destructive) {
                        meetingController.cancelReportGeneration(for: record.id)
                    }
                    .buttonStyle(.bordered)
                    .frame(minHeight: DesignTokens.Target.touch)
                }
            }
            .padding(DesignTokens.Spacing.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.large, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.large, style: .continuous).stroke(DesignTokens.Colors.border, lineWidth: 1))
        } else if let report = record.meetingReport {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                let isPartial = record.reportStatus == .partial || record.reportCoverage?.isPartial == true
                if isPartial {
                    let partialText: String = {
                        if let coverage = record.reportCoverage, coverage.isPartial {
                            return L10n.tr("report.partial.banner", coverage.processedBlocks, coverage.totalBlocks)
                        }
                        return L10n.tr("report.partial.banner_generic")
                    }()
                    HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(DesignTokens.Colors.warning)
                        Text(partialText)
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
                    .accessibilityIdentifier("vokel.detail.partialBanner")
                }

                reportSectionCard(title: L10n.tr("report.section.summary"), icon: "text.quote", iconColor: DesignTokens.Colors.accentTeal, accessibilityID: "vokel.detail.summaryHeading") {
                    Text(report.executiveSummary.isEmpty ? L10n.tr("report.empty.summary") : report.executiveSummary)
                        .font(.body)
                        .foregroundStyle(DesignTokens.Colors.inkPrimary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }

                reportSectionCard(title: L10n.tr("report.section.key_points"), icon: "list.bullet", iconColor: DesignTokens.Colors.accentTeal) {
                    if report.keyPoints.isEmpty {
                        Text(L10n.tr("report.empty.key_points"))
                            .font(.subheadline)
                            .foregroundStyle(DesignTokens.Colors.inkSecondary)
                    } else {
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                            ForEach(report.keyPoints, id: \.self) { point in
                                HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                                    Text("•")
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(DesignTokens.Colors.accentTeal)
                                    Text(point)
                                        .font(.body)
                                        .foregroundStyle(DesignTokens.Colors.inkPrimary)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }

                reportSectionCard(title: L10n.tr("report.section.decisions"), icon: "checkmark.seal", iconColor: DesignTokens.Colors.success) {
                    if report.decisions.isEmpty {
                        Text(L10n.tr("report.empty.decisions"))
                            .font(.subheadline)
                            .foregroundStyle(DesignTokens.Colors.inkSecondary)
                    } else {
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                            ForEach(report.decisions, id: \.self) { decision in
                                HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.footnote)
                                        .foregroundStyle(DesignTokens.Colors.success)
                                        .padding(.top, DesignTokens.Spacing.xs)
                                    Text(decision)
                                        .font(.body)
                                        .foregroundStyle(DesignTokens.Colors.inkPrimary)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }

                reportSectionCard(title: L10n.tr("report.section.actions"), icon: "checklist") {
                    if report.actions.isEmpty {
                        Text(L10n.tr("report.empty.actions"))
                            .font(.subheadline)
                            .foregroundStyle(DesignTokens.Colors.inkSecondary)
                    } else {
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                            ForEach(report.actions) { action in
                                Button {
                                    controller.history.toggleMeetingAction(recordID: record.id, actionID: action.id)
                                } label: {
                                    HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                                        Image(systemName: action.isCompleted ? "checkmark.square.fill" : "square")
                                            .font(.title3)
                                            .foregroundStyle(action.isCompleted ? DesignTokens.Colors.success : DesignTokens.Colors.accent)
                                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                                            Text(action.task)
                                                .font(.body)
                                                .strikethrough(action.isCompleted)
                                                .foregroundStyle(action.isCompleted ? DesignTokens.Colors.inkSecondary : DesignTokens.Colors.inkPrimary)
                                                .multilineTextAlignment(.leading)
                                                .fixedSize(horizontal: false, vertical: true)

                                            Text(actionMeta(action))
                                                .font(.footnote)
                                                .foregroundStyle(DesignTokens.Colors.inkSecondary)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .frame(minHeight: DesignTokens.Target.touch, alignment: .leading)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                if let markers = record.markers, !markers.isEmpty {
                    markersSectionCard(markers: markers, audioFilename: record.audioFilename)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                if let error = record.reportError {
                    HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(DesignTokens.Colors.recording)
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(DesignTokens.Colors.inkPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text(L10n.tr("report.empty.none"))
                        .font(.body)
                        .foregroundStyle(DesignTokens.Colors.inkSecondary)
                }

                let hasText = !record.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                Button {
                    meetingController.startReportGeneration(for: record.id)
                } label: {
                    Label(L10n.tr("report.generate_local"), systemImage: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(hasText ? DesignTokens.Colors.accentOnSolid : DesignTokens.Colors.inkSecondary)
                        .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!hasText)
            }
            .padding(DesignTokens.Spacing.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.large, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.large, style: .continuous).stroke(DesignTokens.Colors.border, lineWidth: 1))
        }
    }

    private func reportSectionCard<Content: View>(
        title: String,
        icon: String,
        iconColor: Color = DesignTokens.Colors.accent,
        accessibilityID: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Image(systemName: icon)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(iconColor)
                Text(title)
                    .font(.headline)
                    .foregroundStyle(DesignTokens.Colors.inkPrimary)
                    .accessibilityIdentifier(accessibilityID ?? "")
            }
            content()
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.large, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.large, style: .continuous).stroke(DesignTokens.Colors.border, lineWidth: 1))
    }

    private func actionMeta(_ action: MeetingAction) -> String {
        let owner = action.owner ?? L10n.tr("report.action.unassigned")
        if let due = action.dueDate, !due.isEmpty {
            return L10n.tr("report.action.due", owner, due)
        }
        return owner
    }

    // MARK: - Transcript & Translation Panes

    private func transcriptPane(for record: DictationRecord) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            if let markers = record.markers, !markers.isEmpty {
                markersSectionCard(markers: markers, audioFilename: record.audioFilename)
            }

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                if let segments = record.segments, !segments.isEmpty {
                    let showLangTag = Set(segments.compactMap { $0.languageCode?.lowercased() }).count > 1
                    ForEach(segments) { segment in
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                            let labelText: String = {
                                let clock = DurationFormatter.clock(segment.timestamp)
                                if showLangTag, let code = segment.languageCode?.uppercased(), !code.isEmpty {
                                    return "\(clock) · \(code)"
                                }
                                return clock
                            }()
                            if let filename = record.audioFilename {
                                Button {
                                    controller.playback.play(filename: filename, from: segment.timestamp)
                                } label: {
                                    Text(labelText)
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                        .fontDesign(.monospaced)
                                        .foregroundStyle(DesignTokens.Colors.accentTeal)
                                }
                                .buttonStyle(.plain)
                            } else {
                                Text(labelText)
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .fontDesign(.monospaced)
                                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
                            }

                            Text(segment.text)
                                .font(.body)
                                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else {
                    let hasText = !record.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    Text(hasText ? record.text : L10n.tr("meeting.active.no_speech_placeholder"))
                        .font(.body)
                        .foregroundStyle(hasText ? DesignTokens.Colors.inkPrimary : DesignTokens.Colors.inkSecondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(DesignTokens.Spacing.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.large, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.large, style: .continuous).stroke(DesignTokens.Colors.border, lineWidth: 1))
        }
    }

    private func translationPane(for record: DictationRecord) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            if let target = record.targetLanguageCode {
                let speakID = "detail.translation.\(record.id.uuidString)"
                let speaking = controller.speechReadout.isSpeaking(sourceID: speakID)
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Image(systemName: "translate")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.accentTeal)
                    Text(L10n.tr("dictate.translation.header", DictationLanguage.displayName(forCode: target)).uppercased())
                        .font(.caption2.weight(.semibold))
                        .fontDesign(.monospaced)
                        .tracking(1.0)
                        .foregroundStyle(DesignTokens.Colors.accentTeal)
                    Spacer(minLength: 0)
                    Button {
                        controller.toggleSpeak(
                            text: record.translatedText ?? "",
                            languageCode: target,
                            sourceID: speakID
                        )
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
                            : L10n.tr("speech.a11y.speak_translation", DictationLanguage.displayName(forCode: target))
                    )
                    .accessibilityIdentifier("vokel.detail.speakTranslation")
                }
            }
            Text(record.translatedText ?? "")
                .font(.body)
                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.large, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.large, style: .continuous).stroke(DesignTokens.Colors.border, lineWidth: 1))
    }

    private func markersSectionCard(markers: [MeetingMarker], audioFilename: String?) -> some View {
        reportSectionCard(title: L10n.tr("report.section.markers"), icon: "flag.fill", accessibilityID: "vokel.detail.markersHeading") {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                ForEach(markers) { marker in
                    Button {
                        if let audioFilename {
                            controller.playback.play(filename: audioFilename, from: marker.timestamp)
                        }
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.md) {
                            Text(DurationFormatter.clock(marker.timestamp))
                                .font(.footnote.monospacedDigit().weight(.semibold))
                                .fontDesign(.monospaced)
                                .foregroundStyle(DesignTokens.Colors.accent)
                            Text(marker.label)
                                .font(.subheadline)
                                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                            if audioFilename != nil {
                                Image(systemName: "play.circle")
                                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
                            }
                        }
                        .frame(minHeight: DesignTokens.Target.touch)
                    }
                    .buttonStyle(.plain)
                    .disabled(audioFilename == nil)
                }
            }
        }
    }

    // MARK: - Copy, Share & Voice Readout Helpers

    private func activeSpeakSourceID(for record: DictationRecord) -> String {
        switch activePane {
        case .report: return "detail.report.\(record.id.uuidString)"
        case .transcript: return "detail.transcript.\(record.id.uuidString)"
        case .translation: return "detail.translation.\(record.id.uuidString)"
        }
    }

    private func toggleSpeakActivePane(for record: DictationRecord) {
        let sourceID = activeSpeakSourceID(for: record)
        switch activePane {
        case .translation:
            let text = record.translatedText ?? record.text
            let lang = record.targetLanguageCode ?? record.languageCode
            controller.toggleSpeak(text: text, languageCode: lang, sourceID: sourceID)
        case .report:
            if let report = record.meetingReport {
                var sections: [String] = []
                if !report.executiveSummary.isEmpty {
                    sections.append(report.executiveSummary)
                }
                if !report.keyPoints.isEmpty {
                    sections.append(report.keyPoints.joined(separator: ". "))
                }
                if !report.decisions.isEmpty {
                    sections.append(report.decisions.joined(separator: ". "))
                }
                let spoken = sections.joined(separator: "\n\n")
                controller.toggleSpeak(
                    text: spoken.isEmpty ? record.text : spoken,
                    languageCode: record.languageCode,
                    sourceID: sourceID
                )
            } else {
                controller.toggleSpeak(text: record.text, languageCode: record.languageCode, sourceID: sourceID)
            }
        case .transcript:
            controller.toggleSpeak(text: record.text, languageCode: record.languageCode, sourceID: sourceID)
        }
    }

    private func activeShareText(for record: DictationRecord) -> String {
        switch activePane {
        case .report:
            return MeetingMarkdownExporter.render(record: record)
        case .transcript:
            return record.text
        case .translation:
            return record.translatedText ?? record.text
        }
    }

    private func copyActivePane(for record: DictationRecord) {
        let text = activeShareText(for: record)
        controller.copyText(text)
        let label: String
        switch activePane {
        case .report: label = L10n.tr("banner.report_copied")
        case .transcript: label = L10n.tr("banner.transcript_copied")
        case .translation: label = L10n.tr("banner.translation_copied")
        }
        copiedMessage = label
        Task {
            try? await Task.sleep(for: .seconds(2.2))
            if copiedMessage == label {
                copiedMessage = nil
            }
        }
    }
}

/// Persistent native audio player bar pinned cleanly at the bottom of `RecordDetailView`.
private struct AudioPlayerBar: View {
    let filename: String
    let fallbackDuration: Double
    @Bindable var playback: AudioPlaybackController

    private var isLoaded: Bool { playback.loadedFilename == filename }
    private var activePlaying: Bool { playback.isPlaying(filename) }
    private var totalDuration: TimeInterval {
        isLoaded && playback.duration > 0 ? playback.duration : max(0.1, fallbackDuration)
    }
    private var currentPos: TimeInterval {
        isLoaded ? playback.currentTime : 0
    }

    var body: some View {
        VStack(spacing: DesignTokens.Spacing.xs) {
            Slider(
                value: Binding(
                    get: { min(currentPos, totalDuration) },
                    set: { newVal in
                        if !isLoaded {
                            playback.play(filename: filename, from: newVal)
                        } else {
                            playback.seek(to: newVal)
                        }
                    }
                ),
                in: 0...totalDuration
            )
            .tint(DesignTokens.Colors.accent)
            .accessibilityLabel(L10n.tr("player.a11y.slider"))

            HStack {
                Text(DurationFormatter.clock(currentPos))
                    .font(.caption.monospacedDigit())
                    .fontDesign(.monospaced)
                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: DesignTokens.Spacing.sm)
                Text(DurationFormatter.clock(totalDuration))
                    .font(.caption.monospacedDigit())
                    .fontDesign(.monospaced)
                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
                    .lineLimit(1)
                    .fixedSize()
            }

            HStack(spacing: DesignTokens.Spacing.xl) {
                Button {
                    if isLoaded {
                        playback.skip(by: -15)
                    }
                } label: {
                    Image(systemName: "gobackward.15")
                        .font(.system(size: 20, weight: .medium))
                        .frame(width: DesignTokens.Target.touch, height: DesignTokens.Target.touch)
                }
                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                .disabled(!isLoaded)
                .accessibilityLabel(L10n.tr("player.a11y.skip_back"))

                Button {
                    playback.togglePlay(filename: filename)
                } label: {
                    Image(systemName: activePlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 38))
                        .foregroundStyle(DesignTokens.Colors.accent)
                        .frame(minWidth: DesignTokens.Target.touch, minHeight: DesignTokens.Target.touch)
                }
                .accessibilityLabel(activePlaying ? L10n.tr("player.a11y.pause") : L10n.tr("player.a11y.play"))

                Button {
                    if isLoaded {
                        playback.skip(by: 15)
                    }
                } label: {
                    Image(systemName: "goforward.15")
                        .font(.system(size: 20, weight: .medium))
                        .frame(width: DesignTokens.Target.touch, height: DesignTokens.Target.touch)
                }
                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                .disabled(!isLoaded)
                .accessibilityLabel(L10n.tr("player.a11y.skip_forward"))
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.top, DesignTokens.Spacing.sm)
        .padding(.bottom, DesignTokens.Spacing.sm)
        .background(DesignTokens.Colors.surface)
        .overlay(alignment: .top) {
            Divider().overlay(DesignTokens.Colors.border)
        }
    }
}
