import SwiftUI

enum HistoryFilter: String, CaseIterable, Identifiable {
    case all
    case dictations
    case meetings

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return L10n.tr("history.filter.all")
        case .dictations: return L10n.tr("history.filter.dictations")
        case .meetings: return L10n.tr("history.filter.meetings")
        }
    }
}

private struct HistoryDaySection: Identifiable {
    let id: Date
    let title: String
    let records: [DictationRecord]
}

struct HistoryView: View {
    @Bindable var controller: DictationController
    @Bindable var meetingController: MeetingController
    @Binding var navigationPath: [UUID]
    @Binding var selectedRecordID: UUID?
    let onResumeInDictate: (DictationRecord) -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var query = ""
    @State private var filter: HistoryFilter = .all
    @State private var confirmClearAll = false
    @State private var pendingDeleteRecord: DictationRecord?
    @State private var showingImportSheet = false

    private var filteredRecords: [DictationRecord] {
        let byKind = controller.history.records.filter { record in
            switch filter {
            case .all: return true
            case .dictations: return record.kind == .dictation
            case .meetings: return record.kind == .meeting
            }
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return byKind }
        return byKind.filter { record in
            record.displayTitle.localizedCaseInsensitiveContains(trimmed)
                || record.text.localizedCaseInsensitiveContains(trimmed)
                || (record.translatedText?.localizedCaseInsensitiveContains(trimmed) ?? false)
                || (record.meetingReport?.executiveSummary.localizedCaseInsensitiveContains(trimmed) ?? false)
        }
    }

    private var daySections: [HistoryDaySection] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: filteredRecords) { record in
            calendar.startOfDay(for: record.createdAt)
        }
        return grouped
            .keys
            .sorted(by: >)
            .map { day in
                let title: String
                if calendar.isDateInToday(day) {
                    title = L10n.tr("history.section.today")
                } else if calendar.isDateInYesterday(day) {
                    title = L10n.tr("history.section.yesterday")
                } else {
                    title = day.formatted(.dateTime.day().month(.wide).year())
                }
                let items = (grouped[day] ?? []).sorted { $0.createdAt > $1.createdAt }
                return HistoryDaySection(id: day, title: title, records: items)
            }
    }

    var body: some View {
        Group {
            if horizontalSizeClass == .regular {
                NavigationSplitView {
                    historyListContent(isSplitView: true)
                } detail: {
                    if let id = selectedRecordID, controller.history.record(for: id) != nil {
                        RecordDetailView(
                            recordID: id,
                            controller: controller,
                            meetingController: meetingController,
                            onResumeInDictate: onResumeInDictate,
                            onDeleted: {
                                selectedRecordID = nil
                            }
                        )
                    } else {
                        ContentUnavailableView(
                            L10n.tr("history.split.placeholder.title"),
                            systemImage: "doc.text",
                            description: Text(L10n.tr("history.split.placeholder.body"))
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(DesignTokens.Colors.background.ignoresSafeArea())
                    }
                }
            } else {
                NavigationStack(path: $navigationPath) {
                    historyListContent(isSplitView: false)
                        .navigationDestination(for: UUID.self) { recordID in
                            RecordDetailView(
                                recordID: recordID,
                                controller: controller,
                                meetingController: meetingController,
                                onResumeInDictate: onResumeInDictate,
                                onDeleted: {
                                    navigationPath.removeAll { $0 == recordID }
                                }
                            )
                        }
                }
            }
        }
    }

    @ViewBuilder
    private func historyListContent(isSplitView: Bool) -> some View {
        Group {
            if controller.history.records.isEmpty {
                ContentUnavailableView {
                    Label(L10n.tr("history.empty.title"), systemImage: "waveform.path")
                } description: {
                    Text(L10n.tr("history.empty.body"))
                } actions: {
                    Button {
                        showingImportSheet = true
                    } label: {
                        Label(L10n.tr("transfer.import.empty_cta"), systemImage: "square.and.arrow.down")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DesignTokens.Colors.accentOnSolid)
                            .frame(minHeight: DesignTokens.Target.touch)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DesignTokens.Colors.background.ignoresSafeArea())
            } else if isSplitView {
                List(selection: $selectedRecordID) {
                    listSectionsContent(isSplitView: true)
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .background(DesignTokens.Colors.background.ignoresSafeArea())
            } else {
                List {
                    listSectionsContent(isSplitView: false)
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .background(DesignTokens.Colors.background.ignoresSafeArea())
            }
        }
        .navigationTitle(L10n.tr("tab.history"))
        .searchable(text: $query, prompt: L10n.tr("history.search.prompt"))
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    showingImportSheet = true
                } label: {
                    Image(systemName: "square.and.arrow.down")
                }
                .accessibilityLabel(L10n.tr("transfer.import.nav_title"))
                .accessibilityIdentifier("vokel.history.importButton")

                if !controller.history.records.isEmpty {
                    Menu {
                        Button(role: .destructive) {
                            confirmClearAll = true
                        } label: {
                            Label(L10n.tr("history.clear_all.menu"), systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel(L10n.tr("history.a11y.options"))
                }
            }
        }
        .sheet(isPresented: $showingImportSheet) {
            ImportRecordingView(
                controller: controller,
                meetingController: meetingController,
                onImported: { recordID in
                    if horizontalSizeClass == .regular {
                        selectedRecordID = recordID
                    } else {
                        navigationPath = [recordID]
                    }
                }
            )
        }
        .confirmationDialog(
            L10n.tr("history.clear_all.title"),
            isPresented: $confirmClearAll,
            titleVisibility: .visible
        ) {
            Button(L10n.tr("history.clear_all.action"), role: .destructive) {
                controller.playback.stop()
                controller.speechReadout.stop()
                for rec in controller.history.records {
                    meetingController.cancelReportGeneration(for: rec.id)
                    meetingController.cancelAudioProcessing(for: rec.id)
                    meetingController.clearCheckpoint(for: rec.id)
                }
                controller.history.clearAll()
                meetingController.purgeOrphanedCheckpoints()
                KeyboardSessionServer.shared.clearSharedLastText()
                controller.startNewDictationSession()
                controller.refreshSavedAudioStorage()
                selectedRecordID = nil
                navigationPath.removeAll()
            }
            Button(L10n.tr("common.cancel"), role: .cancel) {}
        } message: {
            Text(L10n.tr("history.clear_all.message"))
        }
        .confirmationDialog(
            L10n.tr("history.delete.title"),
            isPresented: Binding(
                get: { pendingDeleteRecord != nil },
                set: { if !$0 { pendingDeleteRecord = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(L10n.tr("common.delete"), role: .destructive) {
                if let target = pendingDeleteRecord {
                    performDelete(target)
                }
                pendingDeleteRecord = nil
            }
            Button(L10n.tr("common.cancel"), role: .cancel) {
                pendingDeleteRecord = nil
            }
        } message: {
            if let target = pendingDeleteRecord {
                Text(target.kind == .meeting
                     ? L10n.tr("history.delete.meeting_message", target.displayTitle)
                     : L10n.tr("history.delete.dictation_message"))
            }
        }
    }

    @ViewBuilder
    private func listSectionsContent(isSplitView: Bool) -> some View {
        Section {
            filterPicker
                .listRowInsets(EdgeInsets(
                    top: DesignTokens.Spacing.xs,
                    leading: DesignTokens.Spacing.lg,
                    bottom: DesignTokens.Spacing.xs,
                    trailing: DesignTokens.Spacing.lg
                ))
                .listRowBackground(Color.clear)
        }

        if daySections.isEmpty {
            Section {
                if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ContentUnavailableView.search(text: query)
                        .listRowBackground(Color.clear)
                } else {
                    ContentUnavailableView(
                        filter == .meetings ? L10n.tr("history.empty.meetings.title") : L10n.tr("history.empty.dictations.title"),
                        systemImage: filter == .meetings ? "person.2.wave.2" : "waveform",
                        description: Text(filter == .meetings
                                          ? L10n.tr("history.empty.meetings.body")
                                          : L10n.tr("history.empty.dictations.body"))
                    )
                    .listRowBackground(Color.clear)
                }
            }
        } else {
            ForEach(daySections) { section in
                Section(section.title) {
                    ForEach(section.records) { record in
                        rowContainer(record: record, isSplitView: isSplitView)
                            .listRowBackground(DesignTokens.Colors.surface)
                            .listRowSeparatorTint(DesignTokens.Colors.border)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var filterPicker: some View {
        let picker = Picker(L10n.tr("history.filter.label"), selection: $filter) {
            ForEach(HistoryFilter.allCases) { item in
                Text(item.label).tag(item)
            }
        }
        if dynamicTypeSize.isAccessibilitySize {
            picker.pickerStyle(.menu)
        } else {
            picker.pickerStyle(.segmented)
        }
    }

    @ViewBuilder
    private func rowContainer(record: DictationRecord, isSplitView: Bool) -> some View {
        let content = HistoryRecordRow(
            record: record,
            searchQuery: query,
            isGeneratingReport: meetingController.reportProgress[record.id] != nil
        )

        Group {
            if isSplitView {
                content
                    .tag(record.id)
            } else {
                NavigationLink(value: record.id) {
                    content
                }
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                requestDelete(record)
            } label: {
                Label(L10n.tr("common.delete"), systemImage: "trash")
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                copyPrimary(record)
            } label: {
                Label(L10n.tr("common.copy"), systemImage: "doc.on.doc")
            }
            .tint(DesignTokens.Colors.accent)
        }
        .contextMenu {
            Button {
                controller.copyText(record.text)
            } label: {
                Label(L10n.tr("history.context.copy_transcript"), systemImage: "doc.on.doc")
            }
            if let translated = record.translatedText, !translated.isEmpty {
                Button {
                    controller.copyText(translated)
                } label: {
                    Label(L10n.tr("history.context.copy_translation"), systemImage: "translate")
                }
            }
            if let report = record.meetingReport, !report.executiveSummary.isEmpty {
                Button {
                    controller.copyText(MeetingMarkdownExporter.render(record: record))
                } label: {
                    Label(L10n.tr("history.context.copy_report"), systemImage: "list.bullet.clipboard")
                }
            }
            if record.kind == .dictation {
                Button {
                    onResumeInDictate(record)
                } label: {
                    Label(L10n.tr("history.context.resume"), systemImage: "waveform")
                }
            }
            if !meetingController.encodingAudioRecordIDs.contains(record.id) {
                ShareLink(
                    item: VokelPackageExportItem(record: record),
                    preview: SharePreview(VokelTransferService.suggestedFilename(for: record))
                ) {
                    Label(L10n.tr("transfer.export_package"), systemImage: "ipad.and.iphone")
                }
            }
            Divider()
            Button(role: .destructive) {
                requestDelete(record)
            } label: {
                Label(L10n.tr("common.delete"), systemImage: "trash")
            }
        }
    }

    private func copyPrimary(_ record: DictationRecord) {
        if let report = record.meetingReport, !report.executiveSummary.isEmpty {
            controller.copyText(MeetingMarkdownExporter.render(record: record))
        } else if let translated = record.translatedText, !translated.isEmpty {
            controller.copyText(translated)
        } else {
            controller.copyText(record.text)
        }
    }

    private func requestDelete(_ record: DictationRecord) {
        if record.kind == .meeting || record.audioFilename != nil {
            pendingDeleteRecord = record
        } else {
            performDelete(record)
        }
    }

    private func performDelete(_ record: DictationRecord) {
        if controller.playback.isPlaying(record.audioFilename) {
            controller.playback.stop()
        }
        controller.speechReadout.stop()
        meetingController.cancelReportGeneration(for: record.id)
        meetingController.cancelAudioProcessing(for: record.id)
        meetingController.clearCheckpoint(for: record.id)
        controller.history.delete(id: record.id)
        KeyboardSessionServer.shared.clearSharedLastText()
        if controller.activeRecordID == record.id {
            controller.startNewDictationSession()
        }
        if selectedRecordID == record.id {
            selectedRecordID = nil
        }
        navigationPath.removeAll { $0 == record.id }
        controller.refreshSavedAudioStorage()
    }
}

/// Clean zero-button list row matching Apple Voice Memos / Notes density and full Dynamic Type safety.
private struct HistoryRecordRow: View {
    let record: DictationRecord
    let searchQuery: String
    let isGeneratingReport: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            if record.kind == .meeting {
                HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.xs) {
                    Image(systemName: "person.2.wave.2")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.accentTeal)
                    Text(record.displayTitle)
                        .font(.headline)
                        .foregroundStyle(DesignTokens.Colors.inkPrimary)
                        .lineLimit(2)
                }

                if let summary = previewSnippet {
                    Text(summary)
                        .font(.subheadline)
                        .foregroundStyle(DesignTokens.Colors.inkSecondary)
                        .lineLimit(2)
                }
            } else {
                Text(record.displayTitle)
                    .font(.body)
                    .foregroundStyle(DesignTokens.Colors.inkPrimary)
                    .lineLimit(2)

                if let matchSnippet = translationSearchSnippet {
                    Text(matchSnippet)
                        .font(.subheadline)
                        .foregroundStyle(DesignTokens.Colors.inkSecondary)
                        .lineLimit(2)
                }
            }

            HStack(spacing: DesignTokens.Spacing.xs) {
                if isGeneratingReport {
                    ProgressView()
                        .tint(DesignTokens.Colors.accentTeal)
                        .controlSize(.mini)
                }
                Text(metadataLine)
                    .font(.caption)
                    .fontDesign(.monospaced)
                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, DesignTokens.Spacing.xs)
        .accessibilityElement(children: .combine)
    }

    private var previewSnippet: String? {
        if let summary = record.meetingReport?.executiveSummary, !summary.isEmpty {
            return summary
        }
        let cleaned = record.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private var translationSearchSnippet: String? {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty,
              !record.text.localizedCaseInsensitiveContains(q),
              let translated = record.translatedText,
              translated.localizedCaseInsensitiveContains(q) else {
            return nil
        }
        return translated
    }

    private var metadataLine: String {
        var parts: [String] = []
        parts.append(record.createdAt.formatted(date: .omitted, time: .shortened))
        if record.audioDurationSeconds >= 1 {
            parts.append(record.formattedDuration)
        }
        if let target = record.targetLanguageCode {
            parts.append("\(record.languageCode.uppercased()) → \(target.uppercased())")
        } else {
            parts.append(record.languageCode.uppercased())
        }
        if record.kind == .meeting {
            if isGeneratingReport || record.reportStatus == .generating {
                parts.append(L10n.tr("history.meta.report_generating"))
            } else if record.reportStatus == .partial || record.reportCoverage?.isPartial == true {
                parts.append(L10n.tr("history.meta.report_partial"))
            } else if record.meetingReport != nil {
                parts.append(L10n.tr("history.meta.report_ready"))
            }
        }
        if record.audioFilename != nil {
            parts.append(L10n.tr("history.meta.audio"))
        }
        return parts.joined(separator: " · ")
    }
}
