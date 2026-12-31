import AVFoundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private enum ImportFilePickerKind: Equatable {
    case vokelPackage
    case audio
    case transcript

    var allowedContentTypes: [UTType] {
        switch self {
        case .vokelPackage:
            return [.vokelPackage]
        case .audio:
            // Built strictly from the same allowlist enforced by VokelTransferService.allowedAudioExtensions.
            return VokelTransferService.allowedAudioExtensions
                .sorted()
                .compactMap { UTType(filenameExtension: $0) }
        case .transcript:
            return [.plainText, .vokelMarkdown]
        }
    }
}

private struct StagedAudioSelection: Equatable {
    let stagedURL: URL
    let displayName: String
    let durationSeconds: Double
    let fileSizeBytes: Int64
}

struct ImportRecordingView: View {
    @Bindable var controller: DictationController
    @Bindable var meetingController: MeetingController
    let onImported: (UUID) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var activeFilePicker: ImportFilePickerKind?
    @State private var isFileImporterPresented = false

    @State private var stagedAudio: StagedAudioSelection?
    @State private var transcriptFilename: String?
    @State private var transcriptText = ""
    @State private var title = ""
    @State private var kind: RecordingKind = .meeting
    @State private var language: DictationLanguage
    @State private var transcribeAudioLocally = true
    @State private var autoGenerateReport = true

    @State private var isWorking = false
    @State private var isViewVisible = true
    @State private var activeTask: Task<Void, Never>?
    @State private var workingStatusText: String?
    @State private var errorMessage: String?

    init(
        controller: DictationController,
        meetingController: MeetingController,
        onImported: @escaping (UUID) -> Void
    ) {
        self.controller = controller
        self.meetingController = meetingController
        self.onImported = onImported
        let defaultLang = meetingController.preferredLanguage
        _language = State(initialValue: defaultLang)
    }

    private var hasTranscriptText: Bool {
        // O(1) short-circuit without allocating/trimming large multi-megabyte transcripts on every render.
        transcriptText.contains { !$0.isWhitespace }
    }

    private var canSubmitManualImport: Bool {
        (stagedAudio != nil || hasTranscriptText) && !isWorking
    }

    private var reportAvailability: ContextRefinerAvailability {
        meetingController.reportAvailability(for: language)
    }

    private var formattedAudioMeta: String? {
        guard let stagedAudio else { return nil }
        let dur = DurationFormatter.clock(stagedAudio.durationSeconds)
        let size = ByteCountFormatter.string(fromByteCount: stagedAudio.fileSizeBytes, countStyle: .file)
        return "\(dur) · \(size)"
    }

    private var filenameLineLimit: Int {
        dynamicTypeSize.isAccessibilitySize ? 3 : 2
    }

    var body: some View {
        NavigationStack {
            Form {
                // Section 1: 1-tap full-fidelity .vokel package import (iPad -> iPhone)
                Section {
                    Button {
                        errorMessage = nil
                        activeFilePicker = .vokelPackage
                        isFileImporterPresented = true
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.md) {
                            Image(systemName: "ipad.and.iphone")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(DesignTokens.Colors.accentTeal)
                                .frame(width: DesignTokens.Spacing.xxxl)

                            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                                Text(L10n.tr("transfer.import.pick_package"))
                                    .font(.headline)
                                    .foregroundStyle(DesignTokens.Colors.inkPrimary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text(L10n.tr("transfer.import.pick_package_subtitle"))
                                    .font(.footnote)
                                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(DesignTokens.Colors.inkSecondary)
                        }
                        .frame(minHeight: DesignTokens.Target.touch)
                    }
                    .buttonStyle(.plain)
                    .disabled(isWorking)
                    .accessibilityIdentifier("vokel.import.packageButton")
                } header: {
                    Text(L10n.tr("transfer.import.section_package"))
                } footer: {
                    Text(L10n.tr("transfer.import.section_package_footer"))
                }
                .listRowBackground(DesignTokens.Colors.surface)
                .listRowSeparatorTint(DesignTokens.Colors.border)

                // Section 2: Standalone Audio + Transcript import
                Section {
                    if let audio = stagedAudio {
                        HStack(spacing: DesignTokens.Spacing.md) {
                            Image(systemName: "waveform")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(DesignTokens.Colors.accent)
                            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                                Text(audio.displayName)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(DesignTokens.Colors.inkPrimary)
                                    .lineLimit(filenameLineLimit)
                                    .fixedSize(horizontal: false, vertical: true)
                                if let meta = formattedAudioMeta {
                                    Text(meta)
                                        .font(.caption)
                                        .fontDesign(.monospaced)
                                        .foregroundStyle(DesignTokens.Colors.inkSecondary)
                                }
                            }
                            Spacer(minLength: 0)
                            Button {
                                clearStagedAudio()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
                                    .frame(width: DesignTokens.Target.touch, height: DesignTokens.Target.touch)
                            }
                            .buttonStyle(.plain)
                            .disabled(isWorking)
                            .accessibilityLabel(L10n.tr("transfer.import.remove_audio"))
                        }
                    } else {
                        Button {
                            errorMessage = nil
                            activeFilePicker = .audio
                            isFileImporterPresented = true
                        } label: {
                            HStack(spacing: DesignTokens.Spacing.md) {
                                Image(systemName: "waveform.badge.plus")
                                    .foregroundStyle(DesignTokens.Colors.accent)
                                Text(L10n.tr("transfer.import.pick_audio"))
                                    .foregroundStyle(DesignTokens.Colors.inkPrimary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 0)
                                Text(L10n.tr("transfer.import.optional_badge"))
                                    .font(.caption)
                                    .fontDesign(.monospaced)
                                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
                            }
                            .frame(minHeight: DesignTokens.Target.touch)
                        }
                        .buttonStyle(.plain)
                        .disabled(isWorking)
                        .accessibilityIdentifier("vokel.import.audioButton")
                    }

                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                        AdaptiveRow(spacing: DesignTokens.Spacing.sm) {
                            Button {
                                errorMessage = nil
                                activeFilePicker = .transcript
                                isFileImporterPresented = true
                            } label: {
                                Label(
                                    transcriptFilename ?? L10n.tr("transfer.import.pick_transcript_file"),
                                    systemImage: "doc.text"
                                )
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(DesignTokens.Colors.accentTeal)
                                .lineLimit(filenameLineLimit)
                                .multilineTextAlignment(.leading)
                                .frame(minHeight: DesignTokens.Target.touch)
                            }
                            .buttonStyle(.plain)
                            .disabled(isWorking)
                            .accessibilityIdentifier("vokel.import.transcriptFileButton")

                            Spacer(minLength: 0)

                            if hasTranscriptText {
                                Button {
                                    transcriptText = ""
                                    transcriptFilename = nil
                                } label: {
                                    Text(L10n.tr("transfer.import.clear_text"))
                                        .font(.footnote.weight(.medium))
                                        .foregroundStyle(DesignTokens.Colors.inkSecondary)
                                        .frame(minHeight: DesignTokens.Target.touch)
                                }
                                .buttonStyle(.plain)
                                .disabled(isWorking)
                            } else {
                                Button {
                                    pasteTranscriptFromClipboard()
                                } label: {
                                    Label(L10n.tr("transfer.import.paste"), systemImage: "doc.on.clipboard")
                                        .font(.footnote.weight(.medium))
                                        .foregroundStyle(DesignTokens.Colors.accent)
                                        .frame(minHeight: DesignTokens.Target.touch)
                                }
                                .buttonStyle(.plain)
                                .disabled(isWorking)
                            }
                        }

                        ZStack(alignment: .topLeading) {
                            if transcriptText.isEmpty {
                                Text(L10n.tr("transfer.import.transcript_placeholder"))
                                    .font(.subheadline)
                                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
                                    .padding(.top, DesignTokens.Spacing.sm)
                                    .padding(.horizontal, DesignTokens.Spacing.xs)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                            TextEditor(text: $transcriptText)
                                .font(.body)
                                .foregroundStyle(DesignTokens.Colors.inkPrimary)
                                .scrollContentBackground(.hidden)
                                .frame(minHeight: DesignTokens.Target.minEditorHeight)
                                .disabled(isWorking)
                                .accessibilityLabel(L10n.tr("transfer.import.transcript_a11y_label"))
                                .accessibilityIdentifier("vokel.import.transcriptEditor")
                        }
                        .padding(DesignTokens.Spacing.sm)
                        .background(
                            DesignTokens.Colors.surfaceSecondary,
                            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                                .stroke(DesignTokens.Colors.border, lineWidth: 1)
                        )
                    }
                    .padding(.vertical, DesignTokens.Spacing.xs)

                    if stagedAudio != nil && !hasTranscriptText {
                        Toggle(L10n.tr("transfer.import.transcribe_locally"), isOn: $transcribeAudioLocally)
                            .disabled(isWorking)
                    }
                } header: {
                    Text(L10n.tr("transfer.import.section_manual"))
                } footer: {
                    Text(L10n.tr("transfer.import.section_manual_footer"))
                }
                .listRowBackground(DesignTokens.Colors.surface)
                .listRowSeparatorTint(DesignTokens.Colors.border)

                // Section 3: Recording Details & Report Synthesis
                Section {
                    TextField(L10n.tr("common.title_placeholder"), text: $title)
                        .textInputAutocapitalization(.sentences)
                        .disabled(isWorking)

                    Picker(L10n.tr("detail.info.type"), selection: $kind) {
                        Text(L10n.tr("detail.nav.meeting")).tag(RecordingKind.meeting)
                        Text(L10n.tr("detail.nav.dictation")).tag(RecordingKind.dictation)
                    }
                    .disabled(isWorking)

                    Picker(L10n.tr("meeting.setup.spoken_language"), selection: $language) {
                        ForEach(DictationLanguage.meetingLanguages) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                    .disabled(isWorking)

                    if kind == .meeting {
                        Toggle(
                            L10n.tr("transfer.import.generate_report"),
                            isOn: Binding(
                                get: { reportAvailability.isAvailable && autoGenerateReport },
                                set: { autoGenerateReport = $0 }
                            )
                        )
                        .disabled(isWorking || !reportAvailability.isAvailable)
                    }
                } header: {
                    Text(L10n.tr("transfer.import.section_details"))
                } footer: {
                    if kind == .meeting {
                        switch reportAvailability {
                        case .available:
                            Text(L10n.tr("meeting.setup.footer_available"))
                        case .unavailable(let reason):
                            Text(L10n.tr("meeting.setup.footer_unavailable", reason))
                        }
                    }
                }
                .listRowBackground(DesignTokens.Colors.surface)
                .listRowSeparatorTint(DesignTokens.Colors.border)

                if let errorMessage {
                    Section {
                        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(DesignTokens.Colors.recordingText)
                            Text(errorMessage)
                                .font(.footnote)
                                .foregroundStyle(DesignTokens.Colors.recordingText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .listRowBackground(DesignTokens.Colors.surface)
                }
            }
            .scrollContentBackground(.hidden)
            .background(DesignTokens.Colors.background.ignoresSafeArea())
            .navigationTitle(L10n.tr("transfer.import.nav_title"))
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isWorking)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.tr("common.cancel")) {
                        if isWorking {
                            activeTask?.cancel()
                            activeTask = nil
                        }
                        dismiss()
                    }
                    .accessibilityIdentifier("vokel.import.cancelButton")
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    submitManualImport()
                } label: {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        if isWorking {
                            ProgressView()
                                .tint(DesignTokens.Colors.inkSecondary)
                            Text(workingStatusText ?? L10n.tr("transfer.import.working"))
                                .font(.headline)
                        } else {
                            Image(systemName: "square.and.arrow.down")
                            Text(L10n.tr("transfer.import.submit_button"))
                                .font(.headline)
                        }
                    }
                    .foregroundStyle(canSubmitManualImport ? DesignTokens.Colors.accentOnSolid : DesignTokens.Colors.inkSecondary)
                    .frame(maxWidth: .infinity, minHeight: DesignTokens.Target.touch)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmitManualImport)
                .accessibilityIdentifier("vokel.import.submitButton")
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.md)
                .background(DesignTokens.Colors.background)
            }
            .fileImporter(
                isPresented: $isFileImporterPresented,
                allowedContentTypes: activeFilePicker?.allowedContentTypes ?? [.data],
                allowsMultipleSelection: false
            ) { result in
                let picker = activeFilePicker
                activeFilePicker = nil
                handleFileImporterResult(result, kind: picker)
            }
            .onAppear {
                isViewVisible = true
            }
            .onDisappear {
                isViewVisible = false
                activeTask?.cancel()
                activeTask = nil
                clearStagedAudio()
            }
        }
    }

    // MARK: - Actions

    private func handleFileImporterResult(_ result: Result<[URL], Error>, kind pickerKind: ImportFilePickerKind?) {
        guard let pickerKind else { return }
        switch result {
        case .failure(let error):
            errorMessage = error.localizedDescription
        case .success(let urls):
            guard let pickedURL = urls.first else { return }
            switch pickerKind {
            case .vokelPackage:
                importSelectedVokelPackage(pickedURL)
            case .audio:
                stageSelectedAudio(pickedURL)
            case .transcript:
                loadSelectedTranscript(pickedURL)
            }
        }
    }

    private func importSelectedVokelPackage(_ url: URL) {
        errorMessage = nil
        isWorking = true
        workingStatusText = L10n.tr("transfer.import.working_package")
        activeTask?.cancel()
        activeTask = Task {
            defer {
                isWorking = false
                workingStatusText = nil
                activeTask = nil
            }
            do {
                let record = try await controller.importVokelPackage(from: url, cleanupInboxCopy: false)
                guard isViewVisible, !Task.isCancelled else { return }
                dismiss()
                onImported(record.id)
            } catch is CancellationError {
                return
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func stageSelectedAudio(_ url: URL) {
        errorMessage = nil
        isWorking = true
        workingStatusText = L10n.tr("transfer.import.working_audio")
        activeTask?.cancel()
        activeTask = Task {
            defer {
                isWorking = false
                workingStatusText = nil
                activeTask = nil
            }
            do {
                let staged = try await Task.detached(priority: .userInitiated) { () throws -> StagedAudioSelection in
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer {
                        if accessed { url.stopAccessingSecurityScopedResource() }
                    }
                    let ext = url.pathExtension.lowercased()
                    guard VokelTransferService.allowedAudioExtensions.contains(ext) else {
                        throw VokelTransferError.unsupportedAudioFormat
                    }
                    let vals = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                    guard vals.isRegularFile == true, vals.isSymbolicLink != true else {
                        throw VokelTransferError.unreadableAudio
                    }
                    if let fileSize = vals.fileSize {
                        if fileSize <= 0 { throw VokelTransferError.unreadableAudio }
                        if UInt64(fileSize) > VokelTransferService.maxAudioBytes {
                            throw VokelTransferError.audioTooLarge
                        }
                    }

                    let stagingDir = VokelTransferService.importStagingTemporaryRoot
                    try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
                    let tempCopy = stagingDir.appendingPathComponent("\(UUID().uuidString).\(ext)")
                    try? FileManager.default.removeItem(at: tempCopy)
                    var succeeded = false
                    defer {
                        if !succeeded {
                            try? FileManager.default.removeItem(at: tempCopy)
                        }
                    }

                    let reader = try FileHandle(forReadingFrom: url)
                    defer { try? reader.close() }
                    FileManager.default.createFile(atPath: tempCopy.path, contents: nil)
                    let writer = try FileHandle(forWritingTo: tempCopy)
                    var closed = false
                    defer {
                        if !closed { try? writer.close() }
                    }
                    var copied: UInt64 = 0
                    while true {
                        try Task.checkCancellation()
                        let done: Bool = try autoreleasepool {
                            let chunk = try reader.read(upToCount: VokelTransferService.streamChunkSize) ?? Data()
                            if chunk.isEmpty { return true }
                            copied += UInt64(chunk.count)
                            if copied > VokelTransferService.maxAudioBytes {
                                throw VokelTransferError.audioTooLarge
                            }
                            try writer.write(contentsOf: chunk)
                            return false
                        }
                        if done { break }
                    }
                    try writer.synchronize()
                    try writer.close()
                    closed = true

                    guard copied > 0,
                          let duration = AudioStorage.probeAudioDuration(at: tempCopy),
                          duration <= VokelTransferService.maxDurationSeconds else {
                        throw VokelTransferError.unreadableAudio
                    }

                    succeeded = true
                    return StagedAudioSelection(
                        stagedURL: tempCopy,
                        displayName: url.lastPathComponent,
                        durationSeconds: duration,
                        fileSizeBytes: Int64(copied)
                    )
                }.value

                guard isViewVisible, !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: staged.stagedURL)
                    return
                }
                clearStagedAudio()
                stagedAudio = staged
                if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let stem = URL(fileURLWithPath: staged.displayName)
                        .deletingPathExtension()
                        .lastPathComponent
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !stem.isEmpty {
                        title = stem
                    }
                }
            } catch is CancellationError {
                return
            } catch let err as NSError where VokelTransferService.isStorageOrDiskError(err) {
                errorMessage = VokelTransferError.storageWriteFailed(err.localizedDescription).localizedDescription
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func loadSelectedTranscript(_ url: URL) {
        errorMessage = nil
        isWorking = true
        workingStatusText = L10n.tr("transfer.import.working")
        activeTask?.cancel()
        activeTask = Task {
            defer {
                isWorking = false
                workingStatusText = nil
                activeTask = nil
            }
            do {
                let (rawText, parsed) = try await Task.detached(priority: .userInitiated) { () throws -> (String, ParsedImportedTranscript) in
                    let raw = try VokelTransferService.readTranscriptFile(at: url)
                    let p = try VokelTransferService.parseTranscriptText(raw)
                    return (raw, p)
                }.value
                guard isViewVisible, !Task.isCancelled else { return }
                transcriptText = rawText
                transcriptFilename = url.lastPathComponent
                if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if let suggestion = parsed.titleSuggestion, !suggestion.isEmpty {
                        title = suggestion
                    } else {
                        let stem = url.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !stem.isEmpty {
                            title = stem
                        }
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func pasteTranscriptFromClipboard() {
        errorMessage = nil
        guard let pasted = UIPasteboard.general.string else { return }
        guard pasted.utf8.count <= Int(VokelTransferService.maxTranscriptBytes) else {
            errorMessage = VokelTransferError.transcriptTooLarge.localizedDescription
            return
        }
        let trimmed = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        transcriptText = trimmed
        transcriptFilename = nil
        if let parsed = try? VokelTransferService.parseTranscriptText(trimmed),
           title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let suggestion = parsed.titleSuggestion, !suggestion.isEmpty {
            title = suggestion
        }
    }

    private func submitManualImport() {
        guard canSubmitManualImport else { return }
        errorMessage = nil
        isWorking = true
        let willTranscribe = stagedAudio != nil && !hasTranscriptText && transcribeAudioLocally
        workingStatusText = willTranscribe
            ? L10n.tr("transfer.import.working_transcribing")
            : L10n.tr("transfer.import.working")

        // Transfer staged audio ownership to the import task so sheet dismissal cannot race with reads.
        let ownedAudio = stagedAudio
        stagedAudio = nil
        let textSnapshot = transcriptText
        let kindSnapshot = kind
        let titleSnapshot = title
        let langSnapshot = language
        let autoReportSnapshot = autoGenerateReport && reportAvailability.isAvailable
        let transcribeSnapshot = transcribeAudioLocally

        activeTask?.cancel()
        activeTask = Task {
            var keepStagedForRetry = false
            defer {
                if !keepStagedForRetry, let ownedURL = ownedAudio?.stagedURL {
                    try? FileManager.default.removeItem(at: ownedURL)
                }
                isWorking = false
                workingStatusText = nil
                activeTask = nil
            }
            do {
                let record = try await controller.importExternalRecording(
                    stagedAudioURL: ownedAudio?.stagedURL,
                    originalAudioName: ownedAudio?.displayName,
                    transcriptText: textSnapshot,
                    kind: kindSnapshot,
                    title: titleSnapshot,
                    language: langSnapshot,
                    transcribeAudioIfNoTranscript: transcribeSnapshot,
                    autoGenerateReport: autoReportSnapshot
                )
                guard isViewVisible, !Task.isCancelled else { return }
                dismiss()
                onImported(record.id)
            } catch is CancellationError {
                return
            } catch {
                // Restore staged audio on recoverable error if sheet is still visible so user can retry cleanly.
                if isViewVisible, let ownedAudio {
                    stagedAudio = ownedAudio
                    keepStagedForRetry = true
                }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func clearStagedAudio() {
        if let existing = stagedAudio {
            try? FileManager.default.removeItem(at: existing.stagedURL)
            stagedAudio = nil
        }
    }
}
