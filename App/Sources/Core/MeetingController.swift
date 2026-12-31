import Foundation
import Observation
import os
import UIKit

enum MeetingAudioProcessStage: Equatable, Sendable {
    case diarizing
    case retranscribing
}

enum MeetingPhase: Equatable {
    case idle
    case starting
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

/// Dedicated controller for long-form Meeting sessions: shared TinyASR model cache, durable write-ahead
/// session journal + rotating 5-minute Int16 CAF segments, interruption/route recovery, canonical timestamped
/// segments, crash recovery on launch, and decoupled multi-level hierarchical on-device meeting minutes.
@MainActor
@Observable
final class MeetingController {
    static let shared = MeetingController()

    private let engine = TinyASREngine.shared
    private let recorder = AudioRecorder()
    private let reportGenerator = MeetingReportGenerator()
    let checkpointStore = MeetingReportCheckpointStore()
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
    private(set) var captureWarningMessage: String?
    private(set) var recoveredMeetingsCount: Int = 0

    // Decoupled report generation, post-meeting audio encoding, diarization, and refined re-ASR progress per recordID
    private(set) var reportProgress: [UUID: (current: Int, total: Int)] = [:]
    private(set) var reportStartDates: [UUID: Date] = [:]
    private(set) var reportResumedBaseline: [UUID: Int] = [:]
    private(set) var reportCheckpoints: [UUID: MeetingReportCheckpointSummary] = [:]
    private(set) var reportPausedByBackgroundIDs: Set<UUID> = []
    private var reportCancelledIDs: Set<UUID> = []
    private var reportAutoResumeAttempts: [UUID: Int] = [:]
    private(set) var encodingAudioRecordIDs: Set<UUID> = []
    private(set) var audioProcessingProgress: [UUID: (stage: MeetingAudioProcessStage, progress: Double)] = [:]
    private(set) var audioProcessingError: [UUID: String] = [:]
    private var reportTasks: [UUID: Task<Void, Never>] = [:]
    private var reportTaskTokens: [UUID: UUID] = [:]
    private var audioProcessingTasks: [UUID: Task<Void, Never>] = [:]
    private var audioProcessingTokens: [UUID: UUID] = [:]
    private var sessionParticipants: [String] = []
    private var sessionVocabulary: [String] = []
    private var sessionReportTemplate: MeetingReportTemplate = .auto

    /// True while a post-meeting audio re-transcription holds `TinyASREngine.shared`.
    var isRetranscribingAudio: Bool {
        audioProcessingProgress.values.contains { $0.stage == .retranscribing }
    }

    var isBusyStartingOrActive: Bool {
        isActive || isStartingMeeting
    }

    // Internal recording accounting & crash-safe write-ahead journal
    private var isStartingMeeting = false
    private var didRunCrashRecovery = false
    private var activeSessionID: UUID?
    private var sessionCreatedAt: Date = Date()
    private var journal: MeetingSessionJournal?
    private var asrSegments: [MeetingSegment] = []
    private var systemSegments: [MeetingSegment] = []
    private var lastPersistedSegmentSignature = ""
    private var activeSegmentStartDate: Date?
    private var accumulatedDuration: TimeInterval = 0
    private var timer: Timer?
    private var diskWriter: DiskAudioStreamWriter?
    private var audioChunkContinuation: AsyncStream<[Float]>.Continuation?
    private var liveStreamTask: Task<Void, Never>?
    private var audioStallActive = false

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
                guard let self, self.phase == .recording else { return }
                if self.audioStallActive {
                    self.audioStallActive = false
                    self.captureWarningMessage = nil
                }
                if UIApplication.shared.applicationState == .active {
                    self.pushLevel(level)
                }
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
        recorder.onInterruptionEnded = { [weak self] shouldResume in
            Task { @MainActor [weak self] in
                await self?.handleAudioInterruptionEnded(shouldResume: shouldResume)
            }
        }
        recorder.onCaptureFailure = { [weak self] detail in
            Task { @MainActor [weak self] in
                guard let self, self.phase == .recording else { return }
                self.captureWarningMessage = L10n.tr("meeting.active.capture_warning", detail)
            }
        }
        recorder.onCaptureStalled = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.phase == .recording else { return }
                self.audioStallActive = true
                self.captureWarningMessage = L10n.tr("meeting.active.audio_reconnecting")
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
        if phase == .recording {
            elapsedSeconds = currentElapsedTime()
        }
        attemptPendingBackgroundResumes()
    }

    private func attemptPendingBackgroundResumes() {
        let candidates = Array(reportPausedByBackgroundIDs)
        for recordID in candidates {
            guard reportTasks[recordID] == nil,
                  audioProcessingProgress[recordID] == nil else {
                // Keep queued until current cleanup finishes instead of dropping the ID.
                continue
            }
            guard DictationController.shared.history.record(for: recordID) != nil else {
                reportPausedByBackgroundIDs.remove(recordID)
                reportAutoResumeAttempts.removeValue(forKey: recordID)
                continue
            }
            let attempts = reportAutoResumeAttempts[recordID] ?? 0
            // Cap automatic foreground resume to 1 retry per pause cycle (including pause before block 1).
            guard attempts < 1 else {
                reportPausedByBackgroundIDs.remove(recordID)
                continue
            }
            reportPausedByBackgroundIDs.remove(recordID)
            reportAutoResumeAttempts[recordID] = attempts + 1
            startReportGeneration(for: recordID, resetCheckpoint: false, isAutoResume: true)
        }
    }

    func refreshCheckpoint(for recordID: UUID) {
        guard let rec = DictationController.shared.history.record(for: recordID) else {
            reportCheckpoints.removeValue(forKey: recordID)
            return
        }
        if let summary = checkpointStore.peekSummary(recordID: recordID, expectedRevision: rec.effectiveSourceRevision) {
            reportCheckpoints[recordID] = summary
        } else {
            reportCheckpoints.removeValue(forKey: recordID)
        }
    }

    func clearCheckpoint(for recordID: UUID) {
        _ = checkpointStore.invalidateAndDelete(recordID: recordID)
        reportCheckpoints.removeValue(forKey: recordID)
        reportPausedByBackgroundIDs.remove(recordID)
        reportAutoResumeAttempts.removeValue(forKey: recordID)
        MeetingLocalNotifier.clearNotifications(for: recordID)
    }

    func purgeOrphanedCheckpoints() {
        let history = DictationController.shared.history
        // Never purge checkpoints when history.json failed to load or was quarantined.
        guard !history.persistBlockedDueToReadFailure,
              history.lastPersistenceError == nil,
              history.lastQuarantinedBackupURL == nil else {
            return
        }
        let validIDs = Set(history.records.map(\.id))
        checkpointStore.purgeOrphans(keeping: validIDs)
    }

    // MARK: - Crash Recovery on App Launch

    func recoverOrphanedSessionsIfNeeded() async {
        guard !didRunCrashRecovery else { return }
        didRunCrashRecovery = true

        let activeID = activeSessionID
        let orphaned = await Task.detached(priority: .utility) {
            MeetingSessionJournal.discoverOrphanedSessions(excluding: activeID)
        }.value

        guard !orphaned.isEmpty else { return }

        let dictation = DictationController.shared
        var recoveredCount = 0

        for session in orphaned {
            let sessionID = session.manifest.sessionID
            let existingRecord = dictation.history.record(for: sessionID)

            // Case 1: Crash happened during background AAC encoding after the record was already saved.
            if let existing = existingRecord {
                if existing.audioFilename == nil && session.manifest.saveAudio && !session.audioSegmentURLs.isEmpty {
                    let cafs = session.audioSegmentURLs
                    let encoded = await Task.detached(priority: .utility) {
                        try? AudioStorage.encodeCAFSegmentsToM4AWithStatus(
                            cafURLs: cafs,
                            recordID: sessionID,
                            deleteSourceOnSuccess: false,
                            allowTruncatedFinalSegment: true
                        )
                    }.value
                    if let encoded {
                        if dictation.history.updateAudioFilename(id: sessionID, filename: encoded.filename) {
                            dictation.refreshSavedAudioStorage()
                            if !encoded.hadReadError {
                                MeetingSessionJournal.removeDirectory(session.directory)
                            }
                        } else {
                            // Keep durable CAF directory and remove orphan M4A when history.json write fails.
                            AudioStorage.deleteFile(named: encoded.filename)
                        }
                    }
                } else {
                    MeetingSessionJournal.removeDirectory(session.directory)
                }
                continue
            }

            // Case 2: Crash happened mid-meeting. Recover transcript + audio from durable session directory.
            var recoveredSegments = session.segments
            var recoveredText = recoveredSegments
                .filter(\.isSpeech)
                .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n\n")

            if recoveredText.isEmpty && !session.audioSegmentURLs.isEmpty {
                let langChoice = DictationLanguage(rawValue: session.manifest.languageCode) ?? .auto
                let candidates = session.manifest.candidateLanguageCodes
                let fallback = candidates.first ?? (langChoice == .auto ? "fr" : langChoice.rawValue)
                if let decoded = try? await engine.transcribeCAFSegments(
                    cafURLs: session.audioSegmentURLs,
                    language: langChoice,
                    candidateCodes: candidates,
                    autoFallbackCode: fallback
                ) {
                    recoveredText = decoded.text
                    if !decoded.segments.isEmpty {
                        recoveredSegments = decoded.segments
                    }
                }
            }

            let audioDuration = await Task.detached(priority: .utility) {
                AudioStorage.totalDurationSeconds(of: session.audioSegmentURLs)
            }.value
            let lastTimestamp = max(recoveredSegments.last?.timestamp ?? 0, session.markers.last?.timestamp ?? 0)
            let totalDuration = max(audioDuration, lastTimestamp)

            guard !recoveredText.isEmpty || !session.audioSegmentURLs.isEmpty else {
                MeetingSessionJournal.removeDirectory(session.directory)
                continue
            }

            var savedFilename: String? = nil
            var hadAudioReadError = false
            if session.manifest.saveAudio && !session.audioSegmentURLs.isEmpty {
                let cafs = session.audioSegmentURLs
                let encoded = await Task.detached(priority: .utility) {
                    try? AudioStorage.encodeCAFSegmentsToM4AWithStatus(
                        cafURLs: cafs,
                        recordID: sessionID,
                        deleteSourceOnSuccess: false,
                        allowTruncatedFinalSegment: true
                    )
                }.value
                if let encoded {
                    savedFilename = encoded.filename
                    hadAudioReadError = encoded.hadReadError
                }
            }

            let resolvedLang: String = {
                if let firstSegLang = recoveredSegments.compactMap(\.languageCode).first, !firstSegLang.isEmpty {
                    return firstSegLang
                }
                if session.manifest.languageCode != "auto" {
                    return session.manifest.languageCode
                }
                return session.manifest.candidateLanguageCodes.first ?? "fr"
            }()

            let record = DictationRecord(
                id: sessionID,
                createdAt: session.manifest.createdAt,
                kind: .meeting,
                title: session.manifest.title.isEmpty ? nil : session.manifest.title,
                text: recoveredText,
                languageCode: resolvedLang,
                engineUsed: SpeechEngineChoice.tinyASR.rawValue,
                audioDurationSeconds: totalDuration,
                processingSeconds: 0,
                audioFilename: savedFilename,
                markers: session.markers.isEmpty ? nil : session.markers,
                segments: recoveredSegments.isEmpty ? nil : recoveredSegments,
                meetingReport: nil,
                reportStatus: MeetingReportStatus.none,
                reportError: nil,
                participants: session.manifest.participants,
                meetingVocabulary: session.manifest.meetingVocabulary,
                reportTemplate: session.manifest.reportTemplate
            )
            guard dictation.history.append(record) else {
                // Keep durable session directory intact when HistoryStore fails to persist (e.g. disk full).
                if let savedFilename {
                    AudioStorage.deleteFile(named: savedFilename)
                }
                errorMessage = dictation.history.lastPersistenceError
                continue
            }
            recoveredCount += 1

            // Keep directory if audio encoding failed OR suffered a truncated read error; otherwise clean up.
            if !hadAudioReadError && (!session.manifest.saveAudio || session.audioSegmentURLs.isEmpty || savedFilename != nil) {
                MeetingSessionJournal.removeDirectory(session.directory)
            }
        }

        if recoveredCount > 0 {
            recoveredMeetingsCount += recoveredCount
            dictation.refreshSavedAudioStorage()
        }
    }

    // MARK: - Meeting Lifecycle

    func startMeeting(
        title: String,
        language: DictationLanguage,
        candidateLanguages: [DictationLanguage]? = nil,
        generateReport: Bool,
        saveAudio: Bool,
        participants: [String] = [],
        meetingVocabulary: [String] = [],
        reportTemplate: MeetingReportTemplate = .auto
    ) async -> Bool {
        guard !isActive && !isStartingMeeting else { return false }
        guard audioProcessingTasks.isEmpty else {
            errorMessage = VokelTransferError.transcriptionUnavailableDuringRecording.localizedDescription
            return false
        }
        isStartingMeeting = true
        defer { isStartingMeeting = false }

        // Mutual exclusion with quick dictation, playback, offline speech readout, and imported audio ASR
        let dictation = DictationController.shared
        guard !dictation.isTranscribingImportedAudio else {
            errorMessage = VokelTransferError.transcriptionUnavailableDuringRecording.localizedDescription
            return false
        }
        if dictation.phase == .recording {
            await dictation.stopAndTranscribe()
        } else if dictation.phase.isBusy {
            errorMessage = VokelTransferError.transcriptionUnavailableDuringRecording.localizedDescription
            return false
        }
        dictation.playback.stop()
        dictation.speechReadout.stop()
        if KeyboardSessionServer.shared.isActiveOrArming {
            await KeyboardSessionServer.shared.disarmSession()
        }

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

        let sessionID = UUID()
        activeSessionID = sessionID
        sessionCreatedAt = Date()
        sessionTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        sessionLanguage = language
        sessionCandidateLanguages = effectiveCandidates
        liveDetectedLanguage = language == .auto ? nil : language.rawValue
        sessionGenerateReport = generateReport
        sessionSaveAudio = saveAudio
        sessionParticipants = Self.parseTermList(participants, maxCount: 50)
        sessionVocabulary = Self.parseTermList(meetingVocabulary, maxCount: 100)
        sessionReportTemplate = reportTemplate
        elapsedSeconds = 0
        accumulatedDuration = 0
        asrSegments = []
        systemSegments = []
        segments = []
        lastPersistedSegmentSignature = ""
        livePartialText = ""
        markers = []
        errorMessage = nil
        captureWarningMessage = nil
        audioStallActive = false
        phase = .starting

        let manifest = MeetingSessionManifest(
            sessionID: sessionID,
            createdAt: sessionCreatedAt,
            title: sessionTitle,
            languageCode: language.rawValue,
            candidateLanguageCodes: effectiveCandidates.map(\.rawValue),
            generateReport: generateReport,
            saveAudio: saveAudio,
            participants: sessionParticipants.isEmpty ? nil : sessionParticipants,
            meetingVocabulary: sessionVocabulary.isEmpty ? nil : sessionVocabulary,
            reportTemplate: sessionReportTemplate
        )
        do {
            journal = try MeetingSessionJournal(manifest: manifest)
        } catch {
            journal = nil
            captureWarningMessage = L10n.tr("meeting.active.capture_warning", error.localizedDescription)
        }

        // Stream rotating 5-minute Int16 PCM CAF segments (~115 MB/h) inside durable Application Support session dir.
        if saveAudio {
            let sessionDir = journal?.directory
                ?? MeetingSessionJournal.sessionsRootDirectory.appendingPathComponent(sessionID.uuidString, isDirectory: true)
            do {
                let writer = try DiskAudioStreamWriter(sessionDirectory: sessionDir, segmentDurationSeconds: 300)
                writer.onWriteError = { [weak self] detail in
                    Task { @MainActor [weak self] in
                        self?.captureWarningMessage = L10n.tr("meeting.active.capture_warning", detail)
                    }
                }
                diskWriter = writer
            } catch {
                diskWriter = nil
                captureWarningMessage = L10n.tr("meeting.active.capture_warning", error.localizedDescription)
            }
        } else {
            diskWriter = nil
        }

        let baseHints: [String]
        if sessionLanguage == .auto {
            var seen = Set<String>()
            baseHints = sessionCandidateLanguages.flatMap { dictation.vocabulary.hints(for: $0.rawValue) }
                .filter { seen.insert($0.lowercased()).inserted }
        } else {
            baseHints = dictation.vocabulary.hints(for: sessionLanguage.rawValue)
        }
        let vocabHints = Self.combinedASRHints(
            participants: sessionParticipants,
            meetingVocabulary: sessionVocabulary,
            personalHints: baseHints
        )

        // Open audio stream queue and start microphone capture immediately before waiting on TinyASR pack warmup.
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
            phase = .idle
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
        let (stream, cont) = AsyncStream.makeStream(of: [Float].self, bufferingPolicy: .bufferingNewest(400))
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
                // Keep capturing audio to disk even if live ASR stream encounters an issue, and warn the user.
                await MainActor.run { [weak self] in
                    guard let self, self.isActive else { return }
                    self.captureWarningMessage = L10n.tr("meeting.active.capture_warning", error.localizedDescription)
                }
            }
        }
    }

    private func applyLiveMeetingUpdate(_ update: LiveTranscriptUpdate) {
        guard phase == .recording || phase == .paused || phase == .finalizing else { return }
        liveDetectedLanguage = update.resolvedLanguage
        livePartialText = update.partialText

        if !update.canonicalSegments.isEmpty {
            asrSegments = update.canonicalSegments
            rebuildAndPersistSegmentsIfChanged()
        } else if let delta = update.newCommittedDelta, !delta.isEmpty {
            let timestamp = currentElapsedTime()
            let segLang: String? = sessionLanguage == .auto ? update.resolvedLanguage : sessionLanguage.rawValue
            asrSegments.append(MeetingSegment(timestamp: timestamp, text: delta, languageCode: segLang))
            rebuildAndPersistSegmentsIfChanged()
        }
    }

    private func rebuildAndPersistSegmentsIfChanged() {
        let merged = (asrSegments + systemSegments).sorted { $0.timestamp < $1.timestamp }
        segments = merged
        var hasher = Hasher()
        hasher.combine(merged.count)
        for seg in merged {
            hasher.combine(Int((seg.timestamp * 10).rounded()))
            hasher.combine(seg.endTimestamp.map { Int(($0 * 10).rounded()) } ?? -1)
            hasher.combine(seg.text)
            hasher.combine(seg.speakerID ?? "")
            hasher.combine(seg.effectiveKind.rawValue)
        }
        let sig = "\(merged.count)|\(hasher.finalize())"
        if sig != lastPersistedSegmentSignature {
            lastPersistedSegmentSignature = sig
            journal?.rewriteSegments(merged)
        }
    }

    func addMarker(label: String? = nil) {
        switch phase {
        case .recording, .paused, .interrupted:
            break
        default:
            return
        }
        let ts = currentElapsedTime()
        let index = markers.count + 1
        let text = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalLabel = (text?.isEmpty == false) ? text! : L10n.tr("meeting.active.marker_default", index)
        let marker = MeetingMarker(timestamp: ts, label: finalLabel)
        markers.append(marker)
        journal?.appendMarker(marker)
        cues.notifySuccess(hapticsEnabled: DictationController.shared.hapticsEnabled)
    }

    func pauseMeeting() async {
        guard phase == .recording else { return }
        stopTimer()
        accumulatedDuration = currentElapsedTime()
        activeSegmentStartDate = nil
        elapsedSeconds = accumulatedDuration
        await recorder.pause()
        if let flushed = await engine.flushCurrentTurnOnPause() {
            applyLiveMeetingUpdate(flushed)
        }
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
            captureWarningMessage = nil
            audioStallActive = false
            phase = .recording
            startTimer()
            cues.play(.start, soundEnabled: DictationController.shared.soundsEnabled, hapticsEnabled: DictationController.shared.hapticsEnabled)
        } catch {
            errorMessage = error.localizedDescription
            captureWarningMessage = L10n.tr("meeting.active.capture_warning", error.localizedDescription)
            cues.play(.error, soundEnabled: DictationController.shared.soundsEnabled, hapticsEnabled: DictationController.shared.hapticsEnabled)
        }
    }

    private func handleAudioInterruption() async {
        guard phase == .recording else { return }
        stopTimer()
        let now = Date()
        accumulatedDuration = currentElapsedTime()
        activeSegmentStartDate = nil
        elapsedSeconds = accumulatedDuration
        await recorder.pause()
        if let flushed = await engine.flushCurrentTurnOnPause() {
            applyLiveMeetingUpdate(flushed)
        }
        audioLevels = Array(repeating: 0, count: 7)
        let ts = accumulatedDuration
        systemSegments.append(MeetingSegment(
            timestamp: ts,
            text: L10n.tr("meeting.active.interrupted_segment", DurationFormatter.clock(ts)),
            kind: .interruption
        ))
        rebuildAndPersistSegmentsIfChanged()
        phase = .interrupted(now)
    }

    private func handleAudioInterruptionEnded(shouldResume: Bool) async {
        guard case .interrupted = phase else { return }
        if shouldResume {
            await resumeMeeting()
        }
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
        if let j = journal {
            await j.flush()
            j.remove()
            journal = nil
        }
        activeSessionID = nil
        asrSegments = []
        systemSegments = []
        segments = []
        lastPersistedSegmentSignature = ""
        livePartialText = ""
        markers = []
        elapsedSeconds = 0
        accumulatedDuration = 0
        activeSegmentStartDate = nil
        captureWarningMessage = nil
        audioStallActive = false
    }

    /// Stops recording, finalizes TinyASR (falling back to bounded-RAM CAF file decode if live text is empty),
    /// persists the full transcript to History IMMEDIATELY, and encodes rotating CAF -> M4A asynchronously off MainActor
    /// before deleting the durable session directory.
    func finishMeeting() async -> UUID? {
        guard isActive && phase != .finalizing else { return nil }
        phase = .finalizing
        stopTimer()

        var bgTask: UIBackgroundTaskIdentifier = .invalid
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "Vokel.FinishMeeting") {
            let taskToEnd = bgTask
            bgTask = .invalid
            if taskToEnd != .invalid {
                UIApplication.shared.endBackgroundTask(taskToEnd)
            }
        }
        defer {
            let taskToEnd = bgTask
            bgTask = .invalid
            if taskToEnd != .invalid {
                UIApplication.shared.endBackgroundTask(taskToEnd)
            }
        }

        accumulatedDuration = currentElapsedTime()
        activeSegmentStartDate = nil
        let totalDuration = max(accumulatedDuration, elapsedSeconds)

        let started = CFAbsoluteTimeGetCurrent()
        _ = await recorder.stop()
        audioChunkContinuation?.finish()
        audioChunkContinuation = nil
        await liveStreamTask?.value
        liveStreamTask = nil

        let dictation = DictationController.shared
        let fallbackCode = resolvedReportLanguageCode(for: sessionLanguage, candidates: sessionCandidateLanguages)
        let personalHints = sessionLanguage == .auto
            ? sessionCandidateLanguages.flatMap { dictation.vocabulary.hints(for: $0.rawValue) }
            : dictation.vocabulary.hints(for: sessionLanguage.rawValue)
        let hints = Self.combinedASRHints(
            participants: sessionParticipants,
            meetingVocabulary: sessionVocabulary,
            personalHints: personalHints
        )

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
            if !result.segments.isEmpty {
                asrSegments = result.segments
                rebuildAndPersistSegmentsIfChanged()
            }
        }

        if !livePartialText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let tail = livePartialText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !(asrSegments.last?.text.contains(tail) ?? false) {
                asrSegments.append(MeetingSegment(timestamp: totalDuration, text: tail, languageCode: finalResolvedLang))
                rebuildAndPersistSegmentsIfChanged()
            }
        }

        if finalTranscriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finalTranscriptText = segments
                .filter(\.isSpeech)
                .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n\n")
        }

        var cafURLs: [URL] = []
        var writtenFrames: Int64 = 0
        if let dw = diskWriter {
            writtenFrames = await dw.finish()
            cafURLs = await dw.completedFileURLs()
            diskWriter = nil
        }

        // Real bounded-RAM fallback if live ASR failed or produced empty text while audio exists on disk.
        if finalTranscriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !cafURLs.isEmpty {
            if let recovered = try? await engine.transcribeCAFSegments(
                cafURLs: cafURLs,
                language: sessionLanguage,
                candidateCodes: sessionCandidateLanguages.map(\.rawValue),
                autoFallbackCode: fallbackCode,
                vocabulary: hints
            ) {
                finalTranscriptText = recovered.text
                if !recovered.segments.isEmpty {
                    asrSegments = recovered.segments
                    rebuildAndPersistSegmentsIfChanged()
                }
            }
        }

        let currentJournal = journal
        await currentJournal?.flush()
        journal = nil

        let recordID = activeSessionID ?? UUID()
        let createdAt = sessionCreatedAt
        let finalMarkers = markers
        let finalSegments = segments
        let finalTitle = sessionTitle.isEmpty ? nil : sessionTitle
        let shouldGenerateReport = sessionGenerateReport && !finalTranscriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let shouldEncodeAudio = sessionSaveAudio && writtenFrames > 0 && !cafURLs.isEmpty
        let langCode = resolvedReportLanguageCode(for: sessionLanguage, candidates: sessionCandidateLanguages)
        let procTime = CFAbsoluteTimeGetCurrent() - started
        let finalDuration = max(totalDuration, Double(writtenFrames) / 16_000.0)

        let record = DictationRecord(
            id: recordID,
            createdAt: createdAt,
            kind: .meeting,
            title: finalTitle,
            text: finalTranscriptText,
            languageCode: langCode,
            engineUsed: SpeechEngineChoice.tinyASR.rawValue,
            audioDurationSeconds: finalDuration,
            processingSeconds: procTime,
            audioFilename: nil,
            markers: finalMarkers.isEmpty ? nil : finalMarkers,
            segments: finalSegments.isEmpty ? nil : finalSegments,
            meetingReport: nil,
            reportStatus: shouldGenerateReport ? .generating : MeetingReportStatus.none,
            reportError: nil,
            participants: sessionParticipants.isEmpty ? nil : sessionParticipants,
            meetingVocabulary: sessionVocabulary.isEmpty ? nil : sessionVocabulary,
            reportTemplate: sessionReportTemplate
        )

        // Persist transcript & metadata IMMEDIATELY before encoding AAC audio (zero data loss if killed mid-encode).
        let persisted = dictation.history.append(record)
        dictation.refreshSavedAudioStorage()

        let sessionDirToCleanup = currentJournal?.directory

        // Reset session state immediately so user can open the record or dictate freely.
        activeSessionID = nil
        asrSegments = []
        systemSegments = []
        segments = []
        lastPersistedSegmentSignature = ""
        livePartialText = ""
        markers = []
        elapsedSeconds = 0
        accumulatedDuration = 0
        audioLevels = Array(repeating: 0, count: 7)
        captureWarningMessage = nil
        audioStallActive = false
        phase = .idle

        guard persisted else {
            // Preserve durable session directory so next launch crash-recovery can retry saving once disk space is freed.
            errorMessage = dictation.history.lastPersistenceError
            cues.play(.error, soundEnabled: dictation.soundsEnabled, hapticsEnabled: dictation.hapticsEnabled)
            return nil
        }

        cues.notifySuccess(hapticsEnabled: dictation.hapticsEnabled)

        if shouldEncodeAudio {
            encodeMeetingAudioInBackground(
                cafURLs: cafURLs,
                recordID: recordID,
                sessionDirectory: sessionDirToCleanup
            )
        } else if let sessionDirToCleanup {
            MeetingSessionJournal.removeDirectory(sessionDirToCleanup)
        }

        if shouldGenerateReport {
            startReportGeneration(for: recordID)
        }

        return recordID
    }

    private func encodeMeetingAudioInBackground(
        cafURLs: [URL],
        recordID: UUID,
        sessionDirectory: URL?
    ) {
        encodingAudioRecordIDs.insert(recordID)
        var encodeBGTask: UIBackgroundTaskIdentifier = .invalid
        encodeBGTask = UIApplication.shared.beginBackgroundTask(withName: "Vokel.EncodeMeetingAudio.\(recordID.uuidString)") {
            let taskToEnd = encodeBGTask
            encodeBGTask = .invalid
            if taskToEnd != .invalid {
                UIApplication.shared.endBackgroundTask(taskToEnd)
            }
        }

        Task.detached(priority: .userInitiated) {
            let filename = try? AudioStorage.encodeCAFSegmentsToM4A(
                cafURLs: cafURLs,
                recordID: recordID,
                deleteSourceOnSuccess: false
            )
            await MainActor.run { [weak self] in
                self?.encodingAudioRecordIDs.remove(recordID)
                let dictation = DictationController.shared
                if let filename {
                    if dictation.history.record(for: recordID) != nil {
                        if dictation.history.updateAudioFilename(id: recordID, filename: filename) {
                            dictation.refreshSavedAudioStorage()
                            // Delete durable CAF session directory ONLY after both AAC encoding AND HistoryStore persistence succeeded.
                            if let sessionDirectory {
                                MeetingSessionJournal.removeDirectory(sessionDirectory)
                            }
                        } else {
                            AudioStorage.deleteFile(named: filename)
                        }
                    } else {
                        AudioStorage.deleteFile(named: filename)
                        if let sessionDirectory {
                            MeetingSessionJournal.removeDirectory(sessionDirectory)
                        }
                    }
                }
                let taskToEnd = encodeBGTask
                encodeBGTask = .invalid
                if taskToEnd != .invalid {
                    UIApplication.shared.endBackgroundTask(taskToEnd)
                }
            }
        }
    }

    // MARK: - Decoupled Hierarchical Meeting Report Generation (iOS 26 BGContinuedProcessingTask + Disk Checkpoints)

    func startReportGeneration(for recordID: UUID, resetCheckpoint: Bool = false, isAutoResume: Bool = false) {
        guard audioProcessingProgress[recordID] == nil else { return }
        let history = DictationController.shared.history
        guard let record = history.record(for: recordID) else { return }

        reportTasks[recordID]?.cancel()
        if resetCheckpoint {
            clearCheckpoint(for: recordID)
        } else {
            refreshCheckpoint(for: recordID)
        }
        reportCancelledIDs.remove(recordID)
        reportPausedByBackgroundIDs.remove(recordID)
        if !isAutoResume {
            reportAutoResumeAttempts.removeValue(forKey: recordID)
        }

        let runToken = checkpointStore.claimRun(for: recordID)
        reportTaskTokens[recordID] = runToken
        MeetingLocalNotifier.clearNotifications(for: recordID)
        if record.text.count >= 15_000 || record.audioDurationSeconds >= 1200 {
            MeetingLocalNotifier.requestPermissionIfNeeded()
        }
        let expectedRevision = record.effectiveSourceRevision

        history.updateMeetingReport(id: recordID, report: nil, status: .generating, error: nil)
        let resumedStart = resetCheckpoint ? 0 : (reportCheckpoints[recordID]?.completedChunks ?? 0)
        let initialTotal = max(1, reportCheckpoints[recordID]?.totalChunks ?? 1)
        reportProgress[recordID] = (resumedStart, initialTotal)
        reportStartDates[recordID] = Date()
        reportResumedBaseline[recordID] = resumedStart

        let generator = reportGenerator
        let cpStore = checkpointStore
        let allowResume = !resetCheckpoint
        let title = record.title
        let displayTitle = record.displayTitle
        let text = record.text
        let recordSegments = record.segments
        let markers = record.markers ?? []
        let participants = record.participants ?? []
        let template = record.reportTemplate ?? .auto
        let audioDuration = record.audioDurationSeconds
        let lang = record.languageCode

        let bgTitle = L10n.tr("report.bg.title", displayTitle)
        let bgInitialSubtitle = L10n.tr("report.generating.single")

        let onBaselineReady: @MainActor @Sendable (Int, Int) -> Void = { [weak self] baseline, total in
            guard self?.reportTaskTokens[recordID] == runToken else { return }
            self?.reportResumedBaseline[recordID] = baseline
            self?.reportStartDates[recordID] = Date()
            self?.reportProgress[recordID] = (baseline, max(1, total))
        }
        let onReportStep: @Sendable (Int, Int) async -> Void = { [weak self] current, total in
            await self?.setReportProgress(current, total, for: recordID, token: runToken)
        }
        let didPersistFinal = OSAllocatedUnfairLock(initialState: false)
        let persistFinalReport: @MainActor @Sendable (MeetingReportGenerationResult) throws -> Void = { [weak self] result in
            guard !Task.isCancelled,
                  self?.reportCancelledIDs.contains(recordID) != true,
                  self?.reportTaskTokens[recordID] == runToken else {
                throw CancellationError()
            }
            let finalStatus: MeetingReportStatus = result.coverage.isPartial ? .partial : .ready
            let saved = DictationController.shared.history.updateMeetingReport(
                id: recordID,
                report: result.report,
                status: finalStatus,
                error: nil,
                coverage: result.coverage,
                expectedSourceRevision: expectedRevision
            )
            guard saved else {
                DictationController.shared.history.reconcileStaleGeneratingStatus(id: recordID)
                throw NSError(
                    domain: "ca.gth.vokel.history",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: DictationController.shared.history.lastPersistenceError ?? L10n.tr("transfer.error.unreadable_file")]
                )
            }
            // Mark persisted atomically right on MainActor so a concurrent expiration never re-queues a saved report.
            didPersistFinal.withLock { $0 = true }
            _ = self?.checkpointStore.delete(recordID: recordID, runToken: runToken)
            self?.reportCheckpoints.removeValue(forKey: recordID)
            self?.reportPausedByBackgroundIDs.remove(recordID)
            self?.reportAutoResumeAttempts.removeValue(forKey: recordID)
        }

        let initialCheckpointChunks = resumedStart
        reportTasks[recordID] = Task { [weak self] in
            var shouldResumeIfActive = false
            defer {
                if self?.reportTaskTokens[recordID] == runToken {
                    // Only reset auto-resume budget when durable disk checkpoint actually advanced.
                    let persistedChunks = cpStore.peekSummary(recordID: recordID, expectedRevision: expectedRevision)?.completedChunks ?? 0
                    if persistedChunks > initialCheckpointChunks {
                        self?.reportAutoResumeAttempts.removeValue(forKey: recordID)
                    }
                    self?.reportTaskTokens.removeValue(forKey: recordID)
                    self?.reportProgress.removeValue(forKey: recordID)
                    self?.reportStartDates.removeValue(forKey: recordID)
                    self?.reportResumedBaseline.removeValue(forKey: recordID)
                    self?.reportTasks.removeValue(forKey: recordID)
                    self?.refreshCheckpoint(for: recordID)
                    if shouldResumeIfActive && UIApplication.shared.applicationState == .active {
                        self?.attemptPendingBackgroundResumes()
                    }
                }
            }

            let outcome = await MeetingContinuedTaskRunner.run(
                title: bgTitle,
                initialSubtitle: bgInitialSubtitle
            ) { progressHandle -> Bool in
                let result = try await generator.generateWithCoverage(
                    title: title,
                    transcript: text,
                    segments: recordSegments,
                    markers: markers,
                    participants: participants,
                    template: template,
                    audioDurationSeconds: audioDuration,
                    languageCode: lang,
                    checkpointStore: cpStore,
                    checkpointRecordID: recordID,
                    checkpointRunToken: runToken,
                    allowCheckpointResume: allowResume,
                    sourceRevision: expectedRevision,
                    onBaselineReady: onBaselineReady
                ) { current, total in
                    let subtitle = total > 1
                        ? L10n.tr("report.generating.chunk", current, total)
                        : L10n.tr("report.generating.single")
                    progressHandle.report(completed: current, total: total, subtitle: subtitle)
                    await onReportStep(current, total)
                }
                try Task.checkCancellation()
                // Persist inside the BGContinuedProcessingTask before marking task complete or clearing checkpoint.
                try await persistFinalReport(result)
                await MeetingLocalNotifier.notifyReportReadyIfBackgrounded(recordID: recordID, title: displayTitle)
                return true
            }

            guard self?.reportTaskTokens[recordID] == runToken else { return }
            let explicitlyCancelled = self?.reportCancelledIDs.contains(recordID) == true || outcome.wasCancelled
            let latestCP = cpStore.peekSummary(recordID: recordID, expectedRevision: expectedRevision)
            let isCurrentlyActive = UIApplication.shared.applicationState == .active
            let persistedSuccessfully = didPersistFinal.withLock { $0 }

            if (outcome.value == true || persistedSuccessfully) && !explicitlyCancelled {
                self?.cues.notifySuccess(hapticsEnabled: DictationController.shared.hapticsEnabled)
            } else if explicitlyCancelled {
                let existing = DictationController.shared.history.record(for: recordID)
                let fallbackStatus: MeetingReportStatus = {
                    guard existing?.meetingReport != nil else { return .none }
                    return existing?.reportCoverage?.isPartial == true ? .partial : .ready
                }()
                let updated = DictationController.shared.history.updateMeetingReport(
                    id: recordID,
                    report: nil,
                    status: fallbackStatus,
                    error: nil,
                    expectedSourceRevision: expectedRevision
                )
                if !updated {
                    DictationController.shared.history.reconcileStaleGeneratingStatus(id: recordID)
                }
            } else if outcome.wasExpiredBySystem {
                // System paused background execution after saving the latest block checkpoint:
                // queue clean auto-resume on foreground return and notify the user cleanly if backgrounded!
                self?.reportPausedByBackgroundIDs.insert(recordID)
                DictationController.shared.history.reconcileStaleGeneratingStatus(id: recordID)
                Task {
                    await MeetingLocalNotifier.notifyReportPausedIfBackgrounded(
                        recordID: recordID,
                        title: displayTitle,
                        completed: latestCP?.completedChunks ?? 0,
                        total: latestCP?.totalChunks ?? 1
                    )
                }
                shouldResumeIfActive = true
            } else if let error = outcome.error {
                // Only treat `.rateLimited` / `.transientBackend` as a silent background pause when
                // actually backgrounded (or when rateLimited in foreground with an active checkpoint & remaining auto-resume).
                let isResumableBackgroundPause: Bool = {
                    guard let reportErr = error as? MeetingReportError else { return false }
                    switch reportErr {
                    case .rateLimited:
                        return !isCurrentlyActive
                    case .transientBackend:
                        return !isCurrentlyActive
                    default:
                        return false
                    }
                }()
                if isResumableBackgroundPause {
                    self?.reportPausedByBackgroundIDs.insert(recordID)
                    DictationController.shared.history.reconcileStaleGeneratingStatus(id: recordID)
                    Task {
                        await MeetingLocalNotifier.notifyReportPausedIfBackgrounded(
                            recordID: recordID,
                            title: displayTitle,
                            completed: latestCP?.completedChunks ?? 0,
                            total: latestCP?.totalChunks ?? 1
                        )
                    }
                } else {
                    let updated = DictationController.shared.history.updateMeetingReport(
                        id: recordID,
                        report: nil,
                        status: .failed,
                        error: error.localizedDescription,
                        expectedSourceRevision: expectedRevision
                    )
                    if !updated {
                        DictationController.shared.history.reconcileStaleGeneratingStatus(id: recordID)
                    }
                }
            }
        }
    }

    func cancelReportGeneration(for recordID: UUID) {
        reportCancelledIDs.insert(recordID)
        reportPausedByBackgroundIDs.remove(recordID)
        reportAutoResumeAttempts.removeValue(forKey: recordID)
        MeetingLocalNotifier.clearNotifications(for: recordID)
        reportTasks[recordID]?.cancel()
    }

    // MARK: - Lot 3: On-Device Speaker Diarization & Refined Post-Meeting Re-Transcription

    var isDiarizationSupported: Bool {
        LocalSpeakerDiarizer.shared.modelsAvailable
    }

    func cancelAudioProcessing(for recordID: UUID) {
        audioProcessingTasks[recordID]?.cancel()
    }

    /// Runs 100% local CoreML neural speaker diarization (PyAnnote 3.0 + WeSpeaker INT8) on the saved `.m4a`
    /// inside an iOS 26 `BGContinuedProcessingTask` and aligns detected speakers off `MainActor`.
    func runLocalDiarization(for recordID: UUID) {
        let dictation = DictationController.shared
        guard !isActive && !isStartingMeeting && dictation.phase == .idle
                && !dictation.isTranscribingImportedAudio && !KeyboardSessionServer.shared.isActiveOrArming else {
            audioProcessingError[recordID] = VokelTransferError.transcriptionUnavailableDuringRecording.localizedDescription
            return
        }
        guard let record = dictation.history.record(for: recordID),
              let filename = record.audioFilename else {
            audioProcessingError[recordID] = L10n.tr("transfer.error.missing_source_audio")
            return
        }
        let audioURL = AudioStorage.fileURL(for: filename)
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            audioProcessingError[recordID] = L10n.tr("transfer.error.missing_source_audio")
            return
        }

        audioProcessingTasks[recordID]?.cancel()
        let token = UUID()
        audioProcessingTokens[recordID] = token
        audioProcessingError.removeValue(forKey: recordID)
        audioProcessingProgress[recordID] = (.diarizing, 0.0)

        let declaredCount = record.participants?.count ?? 0
        let expectedSpeakers: Int? = declaredCount >= 2 ? declaredCount : nil
        let existingProfiles = record.speakerProfiles ?? []
        let existingSegments = record.segments ?? []
        let bgTitle = L10n.tr("diarization.bg.title", record.displayTitle)

        let updateAudioProgress: @Sendable (MeetingAudioProcessStage, Double) -> Void = { [weak self] stage, progress in
            Task { @MainActor [weak self] in
                guard self?.audioProcessingTokens[recordID] == token else { return }
                self?.audioProcessingProgress[recordID] = (stage, progress)
            }
        }

        let persistStandaloneDiarization: @MainActor @Sendable ([MeetingSpeakerProfile], [MeetingSegment]?) throws -> Void = { [weak self] mergedProfiles, alignedSegments in
            guard !Task.isCancelled, self?.audioProcessingTokens[recordID] == token else {
                throw CancellationError()
            }
            let saved = DictationController.shared.history.updateDiarization(
                id: recordID,
                speakerProfiles: mergedProfiles,
                segments: alignedSegments
            )
            guard saved else {
                throw NSError(
                    domain: "ca.gth.vokel.history",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: DictationController.shared.history.lastPersistenceError ?? L10n.tr("transfer.error.unreadable_file")]
                )
            }
            self?.clearCheckpoint(for: recordID)
        }

        audioProcessingTasks[recordID] = Task { [weak self] in
            defer {
                if self?.audioProcessingTokens[recordID] == token {
                    self?.audioProcessingTokens.removeValue(forKey: recordID)
                    self?.audioProcessingTasks.removeValue(forKey: recordID)
                    self?.audioProcessingProgress.removeValue(forKey: recordID)
                    if UIApplication.shared.applicationState == .active {
                        self?.attemptPendingBackgroundResumes()
                    }
                }
            }
            let outcome = await MeetingContinuedTaskRunner.run(
                title: bgTitle,
                initialSubtitle: L10n.tr("diarization.progress.diarizing", 0)
            ) { progressHandle -> Bool in
                let result = try await LocalSpeakerDiarizer.shared.diarize(
                    audioURL: audioURL,
                    expectedSpeakerCount: expectedSpeakers
                ) { progress in
                    let pct = Int((progress * 100).rounded())
                    progressHandle.report(completed: pct, total: 100, subtitle: L10n.tr("diarization.progress.diarizing", pct))
                    updateAudioProgress(.diarizing, progress)
                }
                try Task.checkCancellation()

                let alignTask = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    let matched = LocalSpeakerDiarizer.matchPreservedSpeakerNames(
                        previousProfiles: existingProfiles,
                        previousSegments: existingSegments,
                        newProfiles: result.profiles,
                        newTurns: result.turns
                    )
                    try Task.checkCancellation()
                    let speechSegments = existingSegments.filter(\.isSpeech)
                    let aligned: [MeetingSegment]? = speechSegments.count >= 2
                        ? LocalSpeakerDiarizer.assignSpeakers(
                            to: existingSegments,
                            turns: result.turns,
                            profiles: matched
                        )
                        : nil
                    return (matched, aligned)
                }
                let (mergedProfiles, alignedSegments) = try await withTaskCancellationHandler {
                    try await alignTask.value
                } onCancel: {
                    alignTask.cancel()
                }
                try Task.checkCancellation()
                // Persist inside the BGContinuedProcessingTask so iOS suspension never drops completed diarization.
                try await persistStandaloneDiarization(mergedProfiles, alignedSegments)
                return true
            }

            guard !Task.isCancelled, self?.audioProcessingTokens[recordID] == token else { return }
            if outcome.value == true {
                self?.cues.notifySuccess(hapticsEnabled: DictationController.shared.hapticsEnabled)
            } else if outcome.wasExpiredBySystem {
                self?.audioProcessingError[recordID] = L10n.tr("diarization.error.background_expired")
            } else if let error = outcome.error {
                self?.audioProcessingError[recordID] = error.localizedDescription
            }
        }
    }

    /// Re-transcribes the saved `.m4a` locally with TinyASR full-context beam decoding using the meeting's
    /// participants + custom vocabulary hints inside an iOS 26 `BGContinuedProcessingTask`, persists the refined
    /// transcript FIRST, and then runs optional CoreML speaker diarization in an isolated error boundary.
    func runRefinedRetranscription(for recordID: UUID, alsoDiarize: Bool = true) {
        let dictation = DictationController.shared
        guard !isActive && !isStartingMeeting && dictation.phase == .idle
                && !dictation.isTranscribingImportedAudio && !KeyboardSessionServer.shared.isActiveOrArming
                && !isRetranscribingAudio else {
            audioProcessingError[recordID] = VokelTransferError.transcriptionUnavailableDuringRecording.localizedDescription
            return
        }
        guard let record = dictation.history.record(for: recordID),
              let filename = record.audioFilename else {
            audioProcessingError[recordID] = L10n.tr("transfer.error.missing_source_audio")
            return
        }
        let audioURL = AudioStorage.fileURL(for: filename)
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            audioProcessingError[recordID] = L10n.tr("transfer.error.missing_source_audio")
            return
        }

        audioProcessingTasks[recordID]?.cancel()
        reportTasks[recordID]?.cancel()
        let token = UUID()
        audioProcessingTokens[recordID] = token
        audioProcessingError.removeValue(forKey: recordID)
        audioProcessingProgress[recordID] = (.retranscribing, 0.0)

        let existingSegments = record.segments ?? []
        let preservedNonSpeechSegments = existingSegments.filter { !$0.isSpeech }
        let distinctSpeechLangs = Set(
            existingSegments
                .filter(\.isSpeech)
                .compactMap { $0.languageCode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty && $0 != "auto" && DictationLanguage(rawValue: $0) != nil }
        )
        let langChoice: DictationLanguage
        if distinctSpeechLangs.count > 1 {
            langChoice = .auto
        } else if distinctSpeechLangs.count == 1, let singleSegLang = distinctSpeechLangs.first,
                  let parsedSegLang = DictationLanguage(rawValue: singleSegLang) {
            langChoice = parsedSegLang
        } else {
            langChoice = DictationLanguage(rawValue: record.languageCode) ?? .auto
        }
        let fallbackCode: String = {
            if langChoice != .auto { return langChoice.rawValue }
            return record.languageCode.isEmpty ? "fr" : record.languageCode
        }()
        let candidates = Array(Set(Array(distinctSpeechLangs) + meetingCandidateLanguages.map(\.rawValue))).sorted()

        let participants = record.participants ?? []
        let meetingVocab = record.meetingVocabulary ?? []
        let personalHints = dictation.vocabulary.hints(for: fallbackCode)
        let combinedHints = Self.combinedASRHints(
            participants: participants,
            meetingVocabulary: meetingVocab,
            personalHints: personalHints
        )
        let existingProfiles = record.speakerProfiles ?? []
        let shouldDiarize = alsoDiarize && LocalSpeakerDiarizer.shared.modelsAvailable
        let bgTitle = L10n.tr("diarization.bg.title", record.displayTitle)
        let engineRef = engine

        let updateAudioProgress: @Sendable (MeetingAudioProcessStage, Double) -> Void = { [weak self] stage, progress in
            Task { @MainActor [weak self] in
                guard self?.audioProcessingTokens[recordID] == token else { return }
                self?.audioProcessingProgress[recordID] = (stage, progress)
            }
        }
        let persistRefinedStage1: @MainActor @Sendable (String, [MeetingSegment], String, TimeInterval) -> String? = { [weak self] refinedText, mergedSpeechAndSystem, resolvedLanguage, processingSeconds in
            guard !Task.isCancelled, self?.audioProcessingTokens[recordID] == token else { return nil }
            let history = DictationController.shared.history
            guard history.updateRefinedTranscript(
                id: recordID,
                text: refinedText,
                segments: mergedSpeechAndSystem,
                languageCode: resolvedLanguage,
                processingSeconds: processingSeconds
            ) else {
                return history.lastPersistenceError ?? L10n.tr("transfer.error.unreadable_file")
            }
            // Invalidate prior report checkpoint ONLY AFTER refined transcript persistence succeeds.
            self?.clearCheckpoint(for: recordID)
            DictationController.shared.syncActiveRecordAfterExternalUpdate(recordID: recordID)
            return nil
        }
        let persistDiarizationStage2: @MainActor @Sendable ([MeetingSpeakerProfile], [MeetingSegment]) -> String? = { [weak self] matchedProfiles, speakerSegments in
            guard !Task.isCancelled, self?.audioProcessingTokens[recordID] == token else { return nil }
            let history = DictationController.shared.history
            if !history.updateDiarization(
                id: recordID,
                speakerProfiles: matchedProfiles,
                segments: speakerSegments
            ) {
                return history.lastPersistenceError ?? L10n.tr("transfer.error.unreadable_file")
            }
            return nil
        }

        audioProcessingTasks[recordID] = Task { [weak self] in
            defer {
                if self?.audioProcessingTokens[recordID] == token {
                    self?.audioProcessingTokens.removeValue(forKey: recordID)
                    self?.audioProcessingTasks.removeValue(forKey: recordID)
                    self?.audioProcessingProgress.removeValue(forKey: recordID)
                    if UIApplication.shared.applicationState == .active {
                        self?.attemptPendingBackgroundResumes()
                    }
                }
            }

            let outcome = await MeetingContinuedTaskRunner.run(
                title: bgTitle,
                initialSubtitle: L10n.tr("diarization.progress.retranscribing", 0)
            ) { progressHandle -> String? in
                let asrResult = try await engineRef.transcribeAudioFile(
                    at: audioURL,
                    language: langChoice,
                    candidateCodes: candidates,
                    autoFallbackCode: fallbackCode,
                    vocabulary: combinedHints
                ) { progress in
                    let pct = Int((progress * 100).rounded())
                    progressHandle.report(completed: shouldDiarize ? pct / 2 : pct, total: 100, subtitle: L10n.tr("diarization.progress.retranscribing", pct))
                    updateAudioProgress(.retranscribing, progress)
                }
                try Task.checkCancellation()

                let refinedText = asrResult.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !refinedText.isEmpty else {
                    throw TinyASRError.emptyAudio
                }

                let mergedSpeechAndSystem = (asrResult.segments + preservedNonSpeechSegments)
                    .sorted { $0.timestamp < $1.timestamp }

                // Stage 1: Persist refined ASR FIRST on MainActor so diarization failure never discards it!
                if let stage1Error = await persistRefinedStage1(
                    refinedText,
                    mergedSpeechAndSystem,
                    asrResult.resolvedLanguage,
                    asrResult.processingSeconds
                ) {
                    throw NSError(
                        domain: "ca.gth.vokel.history",
                        code: 3,
                        userInfo: [NSLocalizedDescriptionKey: stage1Error]
                    )
                }

                // Stage 2: Optional on-device CoreML diarization in an isolated error boundary.
                if shouldDiarize {
                    updateAudioProgress(.diarizing, 0.0)
                    let expectedCount: Int? = participants.count >= 2 ? participants.count : nil
                    do {
                        let diarization = try await LocalSpeakerDiarizer.shared.diarize(
                            audioURL: audioURL,
                            expectedSpeakerCount: expectedCount
                        ) { progress in
                            let pct = Int((progress * 100).rounded())
                            progressHandle.report(completed: 50 + pct / 2, total: 100, subtitle: L10n.tr("diarization.progress.diarizing", pct))
                            updateAudioProgress(.diarizing, progress)
                        }
                        try Task.checkCancellation()

                        let alignTask = Task.detached(priority: .userInitiated) {
                            try Task.checkCancellation()
                            let matched = LocalSpeakerDiarizer.matchPreservedSpeakerNames(
                                previousProfiles: existingProfiles,
                                previousSegments: existingSegments,
                                newProfiles: diarization.profiles,
                                newTurns: diarization.turns
                            )
                            try Task.checkCancellation()
                            let alignedSpeech: [MeetingSegment]
                            if !asrResult.timedWords.isEmpty {
                                alignedSpeech = LocalSpeakerDiarizer.buildSpeakerAlignedSegments(
                                    from: asrResult.timedWords,
                                    languageCode: asrResult.resolvedLanguage,
                                    turns: diarization.turns,
                                    profiles: matched,
                                    leadSilenceSeconds: 0.3
                                )
                            } else {
                                alignedSpeech = LocalSpeakerDiarizer.assignSpeakers(
                                    to: asrResult.segments,
                                    turns: diarization.turns,
                                    profiles: matched
                                )
                            }
                            let combined = (alignedSpeech + preservedNonSpeechSegments)
                                .sorted { $0.timestamp < $1.timestamp }
                            return (matched, combined)
                        }
                        let (matchedProfiles, speakerSegments): ([MeetingSpeakerProfile], [MeetingSegment]) = try await withTaskCancellationHandler {
                            try await alignTask.value
                        } onCancel: {
                            alignTask.cancel()
                        }

                        try Task.checkCancellation()
                        return await persistDiarizationStage2(matchedProfiles, speakerSegments)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        return error.localizedDescription
                    }
                }
                return nil
            }

            guard !Task.isCancelled, self?.audioProcessingTokens[recordID] == token else { return }
            if let softWarning = outcome.value ?? nil {
                self?.audioProcessingError[recordID] = softWarning
            } else if outcome.wasExpiredBySystem {
                self?.audioProcessingError[recordID] = L10n.tr("diarization.error.background_expired")
            } else if let error = outcome.error {
                self?.audioProcessingError[recordID] = error.localizedDescription
            } else if !outcome.wasCancelled {
                self?.cues.notifySuccess(hapticsEnabled: DictationController.shared.hapticsEnabled)
            }
        }
    }

    static func parseTermList(_ items: [String], maxCount: Int = 100) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in items {
            let trimmed = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            if seen.insert(key).inserted {
                out.append(trimmed)
                if out.count >= maxCount { break }
            }
        }
        return out
    }

    static func splitCommaTerms(_ text: String, maxCount: Int = 100) -> [String] {
        parseTermList(text.components(separatedBy: CharacterSet(charactersIn: ",;\n")), maxCount: maxCount)
    }

    static func combinedASRHints(
        participants: [String],
        meetingVocabulary: [String],
        personalHints: [String]
    ) -> [String] {
        parseTermList(participants + meetingVocabulary + personalHints, maxCount: 200)
    }

    private func setReportProgress(_ current: Int, _ total: Int, for recordID: UUID, token: UUID) {
        guard reportTaskTokens[recordID] == token else { return }
        reportProgress[recordID] = (current, total)
    }

    private func currentElapsedTime() -> TimeInterval {
        let wallClock: TimeInterval
        if let start = activeSegmentStartDate {
            wallClock = accumulatedDuration + Date().timeIntervalSince(start)
        } else {
            wallClock = accumulatedDuration
        }
        return max(wallClock, recorder.capturedDurationSeconds)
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
