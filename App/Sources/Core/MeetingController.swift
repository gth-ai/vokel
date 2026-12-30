import Foundation
import Observation
import UIKit

enum MeetingPhase: Equatable {
    case idle
    case recording
    case paused
    case interrupted(Date)
    case finalizing

    var isActiveSession: Bool {
        switch self {
        case .idle: return false
        default: return true
        }
    }
}

/// Dedicated controller for long-form Meeting sessions (disk-backed audio, pause/resume, interruption recovery,
/// live timestamped segments, instant markers, and decoupled hierarchical on-device meeting minutes).
@MainActor
@Observable
final class MeetingController {
    static let shared = MeetingController()

    private let engine = TinyASREngine()
    private let recorder = AudioRecorder()
    private let reportGenerator = MeetingReportGenerator()
    private let cues = SoundCues()
    private let defaults = UserDefaults.standard

    // Persisted meeting defaults
    var preferredLanguage: DictationLanguage {
        didSet { defaults.set(preferredLanguage.rawValue, forKey: "td.meeting.language") }
    }
    var meetingCandidateLanguages: [DictationLanguage] {
        didSet {
            let codes = meetingCandidateLanguages.map(\.rawValue)
            defaults.set(codes, forKey: "td.meeting.candidateLanguages")
        }
    }
    var generateReportByDefault: Bool {
        didSet { defaults.set(generateReportByDefault, forKey: "td.meeting.generateReport") }
    }
    var saveAudioByDefault: Bool {
        didSet { defaults.set(saveAudioByDefault, forKey: "td.meeting.saveAudio") }
    }

    // Active meeting session state
    private(set) var phase: MeetingPhase = .idle
    private(set) var sessionTitle: String = ""
    private(set) var sessionLanguage: DictationLanguage = .auto
    private(set) var sessionCandidateLanguages: [DictationLanguage] = [.fr, .en]
    private(set) var liveDetectedLanguage: String?
    private(set) var sessionGenerateReport = true
    private(set) var sessionSaveAudio = true
    private(set) var elapsedSeconds: TimeInterval = 0
    private(set) var segments: [MeetingSegment] = []
    private(set) var livePartialText: String = ""
    private(set) var markers: [MeetingMarker] = []
    private(set) var audioLevels: [Float] = Array(repeating: 0, count: 7)
    private(set) var errorMessage: String?

    // Decoupled report generation progress per recordID (does not block starting a new quick dictation!)
    private(set) var reportProgress: [UUID: (current: Int, total: Int)] = [:]
    private var reportTasks: [UUID: Task<Void, Never>] = [:]
    private var reportBackgroundTasks: [UUID: UIBackgroundTaskIdentifier] = [:]

    // Internal recording accounting
    private var activeSegmentStartDate: Date?
    private var accumulatedDuration: TimeInterval = 0
    private var timer: Timer?
    private var diskWriter: DiskAudioStreamWriter?
    private var tempCAFURL: URL?
    private var audioChunkContinuation: AsyncStream<[Float]>.Continuation?
    private var liveStreamTask: Task<Void, Never>?

    init() {
        let defaultLangCode = Locale.preferredLanguages.first?.prefix(2).lowercased() == "en" ? "en" : "fr"
        let savedLang = defaults.string(forKey: "td.meeting.language").flatMap(DictationLanguage.init(rawValue:))
            ?? .auto
        self.preferredLanguage = savedLang
        if let savedCodes = defaults.stringArray(forKey: "td.meeting.candidateLanguages") {
            let parsed = savedCodes.compactMap { DictationLanguage(rawValue: $0) }.filter { $0 != .auto }
            self.meetingCandidateLanguages = parsed.count >= 2 ? parsed : (defaultLangCode == "en" ? [.en, .fr] : [.fr, .en])
        } else {
            self.meetingCandidateLanguages = defaultLangCode == "en" ? [.en, .fr] : [.fr, .en]
        }
        self.generateReportByDefault = defaults.object(forKey: "td.meeting.generateReport") as? Bool ?? true
        self.saveAudioByDefault = defaults.object(forKey: "td.meeting.saveAudio") as? Bool ?? true

        recorder.onLevelUpdate = { [weak self] level in
            Task { @MainActor [weak self] in
                guard let self,
                      self.phase == .recording,
                      UIApplication.shared.applicationState == .active else { return }
                self.pushLevel(level)
            }
        }
        recorder.onSamplesChunk = { [weak self] chunk in
            self?.enqueueChunk(chunk)
        }
        recorder.onInterruption = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.handleAudioInterruption()
            }
        }
    }

    var isActive: Bool { phase.isActiveSession }

    func resolvedReportLanguageCode(for language: DictationLanguage, candidates: [DictationLanguage]? = nil) -> String {
        if language != .auto { return language.rawValue }
        let activeCandidates = (candidates ?? meetingCandidateLanguages).filter { $0 != .auto }
        let uiCode = Bundle.main.preferredLocalizations.first.map { String($0.prefix(2)).lowercased() }
            ?? Locale.preferredLanguages.first.map { String($0.prefix(2)).lowercased() }
            ?? "fr"
        if activeCandidates.contains(where: { $0.rawValue == uiCode }) {
            return uiCode
        }
        return activeCandidates.first?.rawValue ?? "fr"
    }

    func reportAvailability(for language: DictationLanguage) -> ContextRefinerAvailability {
        let code = resolvedReportLanguageCode(for: language)
        return reportGenerator.availability(for: code)
    }

    private nonisolated func enqueueChunk(_ chunk: [Float]) {
        Task { @MainActor [weak self] in
            self?.audioChunkContinuation?.yield(chunk)
        }
    }

    func onReturnToForeground() {
        if phase == .recording, let start = activeSegmentStartDate {
            elapsedSeconds = accumulatedDuration + Date().timeIntervalSince(start)
        }
    }

    // MARK: - Meeting Lifecycle

    func startMeeting(
        title: String,
        language: DictationLanguage,
        candidateLanguages: [DictationLanguage]? = nil,
        generateReport: Bool,
        saveAudio: Bool
    ) async -> Bool {
        guard !isActive else { return false }
        // Mutual exclusion with quick dictation
        let dictation = DictationController.shared
        if dictation.phase == .recording {
            await dictation.stopAndTranscribe()
        }
        dictation.playback.stop()

        let granted = await AudioRecorder.ensureMicrophonePermission()
        guard granted else {
            errorMessage = RecorderError.permissionDenied.localizedDescription
            cues.play(.error, soundEnabled: dictation.soundsEnabled, hapticsEnabled: dictation.hapticsEnabled)
            return false
        }

        let sanitizedCandidates = (candidateLanguages ?? meetingCandidateLanguages).filter { $0 != .auto }
        let effectiveCandidates = sanitizedCandidates.count >= 2 ? sanitizedCandidates : [.fr, .en]

        preferredLanguage = language
        if language == .auto {
            meetingCandidateLanguages = effectiveCandidates
        }
        generateReportByDefault = generateReport
        saveAudioByDefault = saveAudio

        sessionTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        sessionLanguage = language
        sessionCandidateLanguages = effectiveCandidates
        liveDetectedLanguage = language == .auto ? nil : language.rawValue
        sessionGenerateReport = generateReport
        sessionSaveAudio = saveAudio
        elapsedSeconds = 0
        accumulatedDuration = 0
        segments = []
        livePartialText = ""
        markers = []
        errorMessage = nil

        // Always stream audio to a disk CAF file when saving audio (constant tiny RAM even for 2-hour meetings)
        if saveAudio {
            let cafURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("meeting-\(UUID().uuidString).caf")
            do {
                diskWriter = try DiskAudioStreamWriter(tempURL: cafURL)
                tempCAFURL = cafURL
            } catch {
                diskWriter = nil
                tempCAFURL = nil
            }
        } else {
            diskWriter = nil
            tempCAFURL = nil
        }

        let vocabHints: [String]
        if sessionLanguage == .auto {
            var seen = Set<String>()
            vocabHints = sessionCandidateLanguages.flatMap { dictation.vocabulary.hints(for: $0.rawValue) }
                .filter { seen.insert($0.lowercased()).inserted }
        } else {
            vocabHints = dictation.vocabulary.hints(for: sessionLanguage.rawValue)
        }

        startLiveStream(
            language: sessionLanguage,
            candidateCodes: sessionCandidateLanguages.map(\.rawValue),
            fallbackCode: resolvedReportLanguageCode(for: sessionLanguage, candidates: sessionCandidateLanguages),
            vocabulary: vocabHints
        )

        do {
            try await recorder.start(
                preferBuiltInMic: dictation.preferBuiltInMic,
                retainInMemory: false,
                diskStreamWriter: diskWriter
            )
            cues.play(.start, soundEnabled: dictation.soundsEnabled, hapticsEnabled: dictation.hapticsEnabled)
            audioLevels = Array(repeating: 0.08, count: 7)
            activeSegmentStartDate = Date()
            phase = .recording
            startTimer()
            return true
        } catch {
            await cleanUpAbortedSession()
            errorMessage = error.localizedDescription
            cues.play(.error, soundEnabled: dictation.soundsEnabled, hapticsEnabled: dictation.hapticsEnabled)
            return false
        }
    }

    private func startLiveStream(
        language: DictationLanguage,
        candidateCodes: [String],
        fallbackCode: String,
        vocabulary: [String]
    ) {
        audioChunkContinuation?.finish()
        let (stream, cont) = AsyncStream.makeStream(of: [Float].self)
        audioChunkContinuation = cont
        let engineRef = engine

        liveStreamTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                _ = try await engineRef.startLiveSession(
                    language: language,
                    autoFallbackCode: fallbackCode,
                    candidateCodes: candidateCodes,
                    continuousLanguageSwitching: language == .auto,
                    contextText: nil,
                    vocabulary: vocabulary
                )
                for await chunk in stream {
                    if Task.isCancelled { break }
                    if let update = try await engineRef.pushLiveAudio(chunk) {
                        await MainActor.run { [weak self] in
                            self?.applyLiveMeetingUpdate(update)
                        }
                    }
                }
            } catch {
                // Keep capturing audio to disk even if live ASR stream encounters an issue.
            }
        }
    }

    private func applyLiveMeetingUpdate(_ update: LiveTranscriptUpdate) {
        guard phase == .recording else { return }
        liveDetectedLanguage = update.resolvedLanguage
        livePartialText = update.partialText

        if let delta = update.newCommittedDelta, !delta.isEmpty {
            let timestamp = currentElapsedTime()
            let segLang: String? = sessionLanguage == .auto ? update.resolvedLanguage : sessionLanguage.rawValue
            segments.append(MeetingSegment(timestamp: timestamp, text: delta, languageCode: segLang))
        }
    }

    func addMarker(label: String? = nil) {
        guard phase == .recording || phase == .paused else { return }
        let ts = currentElapsedTime()
        let index = markers.count + 1
        let text = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalLabel = (text?.isEmpty == false) ? text! : L10n.tr("meeting.active.marker_default", index)
        markers.append(MeetingMarker(timestamp: ts, label: finalLabel))
        cues.notifySuccess(hapticsEnabled: DictationController.shared.hapticsEnabled)
    }

    func pauseMeeting() async {
        guard phase == .recording else { return }
        stopTimer()
        if let start = activeSegmentStartDate {
            accumulatedDuration += Date().timeIntervalSince(start)
            activeSegmentStartDate = nil
            elapsedSeconds = accumulatedDuration
        }
        await recorder.pause()
        audioLevels = Array(repeating: 0, count: 7)
        phase = .paused
        cues.play(.stop, soundEnabled: DictationController.shared.soundsEnabled, hapticsEnabled: DictationController.shared.hapticsEnabled)
    }

    func resumeMeeting() async {
        let canResume: Bool
        switch phase {
        case .paused, .interrupted: canResume = true
        default: canResume = false
        }
        guard canResume else { return }

        do {
            try await recorder.resume(preferBuiltInMic: DictationController.shared.preferBuiltInMic)
            activeSegmentStartDate = Date()
            phase = .recording
            startTimer()
            cues.play(.start, soundEnabled: DictationController.shared.soundsEnabled, hapticsEnabled: DictationController.shared.hapticsEnabled)
        } catch {
            errorMessage = error.localizedDescription
            cues.play(.error, soundEnabled: DictationController.shared.soundsEnabled, hapticsEnabled: DictationController.shared.hapticsEnabled)
        }
    }

    private func handleAudioInterruption() async {
        guard phase == .recording else { return }
        stopTimer()
        let now = Date()
        if let start = activeSegmentStartDate {
            accumulatedDuration += now.timeIntervalSince(start)
            activeSegmentStartDate = nil
            elapsedSeconds = accumulatedDuration
        }
        await recorder.pause()
        audioLevels = Array(repeating: 0, count: 7)
        let ts = accumulatedDuration
        segments.append(MeetingSegment(timestamp: ts, text: L10n.tr("meeting.active.interrupted_segment", DurationFormatter.clock(ts))))
        phase = .interrupted(now)
    }

    func abandonMeeting() async {
        stopTimer()
        _ = await recorder.stop()
        await cleanUpAbortedSession()
        cues.play(.cancel, soundEnabled: DictationController.shared.soundsEnabled, hapticsEnabled: DictationController.shared.hapticsEnabled)
        phase = .idle
    }

    private func cleanUpAbortedSession() async {
        audioChunkContinuation?.finish()
        audioChunkContinuation = nil
        liveStreamTask?.cancel()
        await liveStreamTask?.value
        liveStreamTask = nil
        await engine.cancelLiveSession()
        if let dw = diskWriter {
            _ = await dw.finish()
            diskWriter = nil
        }
        if let caf = tempCAFURL {
            try? FileManager.default.removeItem(at: caf)
            tempCAFURL = nil
        }
        segments = []
        livePartialText = ""
        markers = []
        elapsedSeconds = 0
        accumulatedDuration = 0
        activeSegmentStartDate = nil
    }

    /// Stops recording, persists audio (.m4a) + full transcript IMMEDIATELY before generating minutes,
    /// returns the new `DictationRecord.ID` so the UI opens `RecordDetailView` immediately without blocking.
    func finishMeeting() async -> UUID? {
        guard isActive && phase != .finalizing else { return nil }
        phase = .finalizing
        stopTimer()

        let bgTask = UIApplication.shared.beginBackgroundTask(withName: "Vokel.FinishMeeting")
        defer {
            if bgTask != .invalid {
                UIApplication.shared.endBackgroundTask(bgTask)
            }
        }

        if let start = activeSegmentStartDate {
            accumulatedDuration += Date().timeIntervalSince(start)
            activeSegmentStartDate = nil
        }
        let totalDuration = max(accumulatedDuration, elapsedSeconds)

        let started = CFAbsoluteTimeGetCurrent()
        _ = await recorder.stop()
        audioChunkContinuation?.finish()
        audioChunkContinuation = nil
        await liveStreamTask?.value
        liveStreamTask = nil

        // Finalize TinyASR session
        let dictation = DictationController.shared
        let fallbackCode = resolvedReportLanguageCode(for: sessionLanguage, candidates: sessionCandidateLanguages)
        let hints = sessionLanguage == .auto
            ? sessionCandidateLanguages.flatMap { dictation.vocabulary.hints(for: $0.rawValue) }
            : dictation.vocabulary.hints(for: sessionLanguage.rawValue)
        var finalTranscriptText = ""
        var finalResolvedLang = liveDetectedLanguage ?? fallbackCode
        if let result = try? await engine.finishLiveSession(
            allCapturedSamples: [],
            language: sessionLanguage,
            autoFallbackCode: fallbackCode,
            vocabulary: hints
        ) {
            finalTranscriptText = result.text
            finalResolvedLang = result.resolvedLanguage
        }

        if !livePartialText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let tail = livePartialText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !(segments.last?.text.contains(tail) ?? false) {
                segments.append(MeetingSegment(timestamp: totalDuration, text: tail, languageCode: finalResolvedLang))
            }
        }
        if finalTranscriptText.isEmpty {
            finalTranscriptText = segments.map(\.text).joined(separator: "\n\n")
        }

        let recordID = UUID()
        var savedAudioFilename: String? = nil
        if let dw = diskWriter {
            let writtenFrames = await dw.finish()
            diskWriter = nil
            if let caf = tempCAFURL {
                tempCAFURL = nil
                if sessionSaveAudio && writtenFrames > 0 {
                    savedAudioFilename = await Task.detached(priority: .userInitiated) {
                        try? AudioStorage.encodeCAFToM4A(cafURL: caf, recordID: recordID)
                    }.value
                } else {
                    try? FileManager.default.removeItem(at: caf)
                }
            }
        }

        let finalMarkers = markers
        let finalSegments = segments
        let finalTitle = sessionTitle.isEmpty ? nil : sessionTitle
        let shouldGenerateReport = sessionGenerateReport && !finalTranscriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let langCode = resolvedReportLanguageCode(for: sessionLanguage, candidates: sessionCandidateLanguages)
        let procTime = CFAbsoluteTimeGetCurrent() - started

        let record = DictationRecord(
            id: recordID,
            kind: .meeting,
            title: finalTitle,
            text: finalTranscriptText.isEmpty ? L10n.tr("meeting.active.no_speech_placeholder") : finalTranscriptText,
            languageCode: langCode,
            engineUsed: SpeechEngineChoice.tinyASR.rawValue,
            audioDurationSeconds: totalDuration,
            processingSeconds: procTime,
            audioFilename: savedAudioFilename,
            markers: finalMarkers.isEmpty ? nil : finalMarkers,
            segments: finalSegments.isEmpty ? nil : finalSegments,
            meetingReport: nil,
            reportStatus: shouldGenerateReport ? .generating : MeetingReportStatus.none,
            reportError: nil
        )

        dictation.history.append(record)
        dictation.refreshSavedAudioStorage()

        // Reset session state immediately so user can browse or dictate freely
        segments = []
        livePartialText = ""
        markers = []
        elapsedSeconds = 0
        accumulatedDuration = 0
        audioLevels = Array(repeating: 0, count: 7)
        phase = .idle
        cues.notifySuccess(hapticsEnabled: dictation.hapticsEnabled)

        if shouldGenerateReport {
            startReportGeneration(for: recordID)
        }

        return recordID
    }

    // MARK: - Decoupled Hierarchical Meeting Report Generation

    func startReportGeneration(for recordID: UUID) {
        let history = DictationController.shared.history
        guard let record = history.record(for: recordID) else { return }

        reportTasks[recordID]?.cancel()
        history.updateMeetingReport(id: recordID, report: nil, status: .generating, error: nil)
        reportProgress[recordID] = (0, 1)

        let bgID = UIApplication.shared.beginBackgroundTask(withName: "Vokel.MeetingReport.\(recordID.uuidString)") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endReportBackgroundTask(for: recordID)
            }
        }
        reportBackgroundTasks[recordID] = bgID

        let generator = reportGenerator
        let title = record.title
        let text = record.text
        let markers = record.markers ?? []
        let lang = record.languageCode

        reportTasks[recordID] = Task { [weak self] in
            defer {
                self?.reportProgress.removeValue(forKey: recordID)
                self?.reportTasks.removeValue(forKey: recordID)
                self?.endReportBackgroundTask(for: recordID)
            }
            do {
                let report = try await generator.generate(
                    title: title,
                    transcript: text,
                    markers: markers,
                    languageCode: lang
                ) { [weak self] current, total in
                    await self?.setReportProgress(current, total, for: recordID)
                }
                guard !Task.isCancelled else { return }
                DictationController.shared.history.updateMeetingReport(
                    id: recordID,
                    report: report,
                    status: .ready,
                    error: nil
                )
                self?.cues.notifySuccess(hapticsEnabled: DictationController.shared.hapticsEnabled)
            } catch is CancellationError {
                let existing = DictationController.shared.history.record(for: recordID)?.meetingReport
                DictationController.shared.history.updateMeetingReport(
                    id: recordID,
                    report: nil,
                    status: existing != nil ? .ready : .none,
                    error: nil
                )
            } catch {
                DictationController.shared.history.updateMeetingReport(
                    id: recordID,
                    report: nil,
                    status: .failed,
                    error: error.localizedDescription
                )
            }
        }
    }

    func cancelReportGeneration(for recordID: UUID) {
        reportTasks[recordID]?.cancel()
    }

    private func setReportProgress(_ current: Int, _ total: Int, for recordID: UUID) {
        reportProgress[recordID] = (current, total)
    }

    private func endReportBackgroundTask(for recordID: UUID) {
        guard let id = reportBackgroundTasks.removeValue(forKey: recordID), id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
    }

    private func currentElapsedTime() -> TimeInterval {
        if let start = activeSegmentStartDate {
            return accumulatedDuration + Date().timeIntervalSince(start)
        }
        return accumulatedDuration
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.phase == .recording else { return }
                self.elapsedSeconds = self.currentElapsedTime()
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func pushLevel(_ level: Float) {
        var next = audioLevels
        if next.count >= 7 { next.removeFirst() }
        next.append(max(0.08, level))
        audioLevels = next
    }
}
