import Foundation
import Observation
import Translation
import UIKit

enum DictationPhase: Equatable {
    case idle
    case starting
    case loadingModel(String)
    case recording
    case stopping
    case transcribing
    case error(String)

    var isBusy: Bool {
        switch self {
        case .starting, .loadingModel, .stopping, .transcribing: return true
        default: return false
        }
    }
}

@MainActor
@Observable
final class DictationController {
    static let shared = DictationController()

    // Core dependencies (shared TinyASREngine avoids duplicating ~70 MB model packs across Dictate & Meeting)
    let engine = TinyASREngine.shared
    let vocabulary = VocabularyStore()
    let history = HistoryStore()
    let translator = AppleOnDeviceTranslator()
    let contextualRefiner = ContextualRefiner()
    let playback = AudioPlaybackController()
    let speechReadout = SpeechReadoutController()
    private let translationCoordinator: RealtimeTranslationCoordinator
    private let recorder = AudioRecorder()
    private let cues = SoundCues()
    private let defaults = UserDefaults.standard

    // Persisted settings
    var selectedLanguage: DictationLanguage {
        didSet {
            defaults.set(selectedLanguage.rawValue, forKey: "td.language")
            // Prevent FR -> FR same-language translation pill confusion
            if selectedLanguage != .auto && translationTarget.languageCode == selectedLanguage.rawValue {
                translationTarget = .off
            }
            prewarmSelectedModel()
            refreshAppleSpeechStatus()
            refreshTranslationAvailability()
            refreshContextualRefinerAvailability()
            KeyboardSessionServer.shared.syncPreferencesFromHost(language: selectedLanguage, translationTarget: translationTarget)
        }
    }
    var translationTarget: TranslationTarget {
        didSet {
            if selectedLanguage != .auto && translationTarget.languageCode == selectedLanguage.rawValue {
                translationTarget = .off
                return
            }
            defaults.set(translationTarget.rawValue, forKey: "td.translationTarget")
            handleTranslationTargetChanged()
            KeyboardSessionServer.shared.syncPreferencesFromHost(language: selectedLanguage, translationTarget: translationTarget)
        }
    }
    var selectedEngine: SpeechEngineChoice {
        didSet { defaults.set(selectedEngine.rawValue, forKey: "td.engine") }
    }
    var liveStreamingEnabled: Bool {
        didSet { defaults.set(liveStreamingEnabled, forKey: "td.liveStreaming") }
    }
    var contextualRefinementEnabled: Bool {
        didSet { defaults.set(contextualRefinementEnabled, forKey: "td.contextualRefinement") }
    }
    var saveAudioEnabled: Bool {
        didSet { defaults.set(saveAudioEnabled, forKey: "td.saveAudio") }
    }
    var autoCopy: Bool {
        didSet { defaults.set(autoCopy, forKey: "td.autoCopy") }
    }
    var autoCopyTarget: AutoCopyTarget {
        didSet { defaults.set(autoCopyTarget.rawValue, forKey: "td.autoCopyTarget") }
    }
    var autoSpeakTranslation: Bool {
        didSet { defaults.set(autoSpeakTranslation, forKey: "td.autoSpeakTranslation") }
    }
    var speechRatePreset: SpeechRatePreset {
        didSet { defaults.set(speechRatePreset.rawValue, forKey: "td.speechRate") }
    }
    var continuationEnabled: Bool {
        didSet { defaults.set(continuationEnabled, forKey: "td.continuation") }
    }
    var soundsEnabled: Bool {
        didSet { defaults.set(soundsEnabled, forKey: "td.sounds") }
    }
    var hapticsEnabled: Bool {
        didSet { defaults.set(hapticsEnabled, forKey: "td.haptics") }
    }
    var preferBuiltInMic: Bool {
        didSet { defaults.set(preferBuiltInMic, forKey: "td.preferBuiltInMic") }
    }
    var themeMode: AppThemeMode {
        didSet {
            defaults.set(themeMode.rawValue, forKey: "td.themeMode")
            KeyboardSessionServer.shared.syncSharedSessionMetadata()
        }
    }

    // Live UI state
    private(set) var phase: DictationPhase = .idle
    var transcript: String = ""
    private(set) var liveBaseTranscript: String = ""
    private(set) var liveCommittedText: String = ""
    private(set) var livePartialText: String = ""
    private(set) var liveDetectedLanguage: String?
    private(set) var liveEngineName: String?

    // Real-time translation state
    private(set) var translatedTranscript: String = ""
    private(set) var translationPackStatus: TranslationPackStatus = .inactive
    private(set) var isTranslating = false
    var translationDownloadConfiguration: TranslationSession.Configuration?

    // Contextual homophone refinement state (reversible)
    private(set) var contextualRefinerAvailability: ContextRefinerAvailability = .unavailable(L10n.tr("error.ai.checking"))
    private(set) var isRefiningContext = false
    private(set) var lastContextualChanges: [ContextualChange] = []
    private var preRefinementTranscript: String?

    private(set) var activeRecordID: UUID?
    private(set) var activeAudioFilename: String?
    private(set) var savedAudioBytes: Int64 = 0
    private(set) var lastResolvedLanguage: String?
    private(set) var lastEngineUsed: String?
    private(set) var lastProcessingSeconds: Double?
    private(set) var lastAudioSeconds: Double?
    private(set) var audioLevels: [Float] = Array(repeating: 0, count: 7)
    private(set) var recordingElapsed: TimeInterval = 0
    private(set) var copiedBannerText: String?
    private(set) var microphonePermissionDenied = false
    private(set) var suggestedTerms: [VocabularyStore.Change] = []
    private(set) var feedbackMessage: String?

    // Cross-device package / external audio & transcript import state
    var pendingOpenedRecordID: UUID?
    var lastImportedRecordID: UUID?
    var importErrorMessage: String?
    private(set) var isImportingExternalFile = false
    private(set) var isTranscribingImportedAudio = false
    private var incomingImportQueue: [URL] = []
    private var activeIncomingURLKeys: Set<String> = []
    private var incomingQueueTask: Task<Void, Never>?

    // Apple Speech status
    private(set) var appleSpeechAssetInstalled = false
    private(set) var appleSpeechDownloading = false

    // Internal tracking
    private var continuation = Continuation()
    private var editRevision = 0
    private var lastInsertedText: String?
    private var recordingStartDate: Date?
    private var elapsedTimer: Timer?
    private var bannerTask: Task<Void, Never>?
    private var editDebounceTask: Task<Void, Never>?
    private var editPersistTask: Task<Void, Never>?
    private var retranslateTask: Task<Void, Never>?
    private var sessionGeneration: UInt64 = 0
    private var isProgrammaticEdit = false
    private(set) var pendingClipboardText: String?
    private var transcriptionBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    // Ordered FIFO live streaming pipeline
    private var audioChunkContinuation: AsyncStream<[Float]>.Continuation?
    private var liveStreamTask: Task<Void, Never>?
    private var activeAppleLiveSession: AppleSpeechLiveSession?
    private var liveSessionActive = false
    private var lastLiveCommitTranslationSource = ""

    init() {
        let translatorInstance = self.translator
        self.translationCoordinator = RealtimeTranslationCoordinator(translator: translatorInstance)

        let savedLang = defaults.string(forKey: "td.language").flatMap(DictationLanguage.init(rawValue:)) ?? .auto
        let savedTarget = defaults.string(forKey: "td.translationTarget").flatMap(TranslationTarget.init(rawValue:)) ?? .off
        let savedEngine = defaults.string(forKey: "td.engine").flatMap(SpeechEngineChoice.init(rawValue:)) ?? .tinyASR
        let savedCopyTarget = defaults.string(forKey: "td.autoCopyTarget").flatMap(AutoCopyTarget.init(rawValue:)) ?? .translationWhenActive

        self.selectedLanguage = savedLang
        self.translationTarget = savedTarget
        self.selectedEngine = savedEngine
        self.liveStreamingEnabled = defaults.object(forKey: "td.liveStreaming") as? Bool ?? true
        self.contextualRefinementEnabled = defaults.object(forKey: "td.contextualRefinement") as? Bool ?? true
        self.saveAudioEnabled = defaults.object(forKey: "td.saveAudio") as? Bool ?? true
        self.autoCopy = defaults.object(forKey: "td.autoCopy") as? Bool ?? true
        self.autoCopyTarget = savedCopyTarget
        self.autoSpeakTranslation = defaults.object(forKey: "td.autoSpeakTranslation") as? Bool ?? false
        self.speechRatePreset = defaults.string(forKey: "td.speechRate").flatMap(SpeechRatePreset.init(rawValue:)) ?? .normal
        self.continuationEnabled = defaults.object(forKey: "td.continuation") as? Bool ?? true
        self.soundsEnabled = defaults.object(forKey: "td.sounds") as? Bool ?? true
        self.hapticsEnabled = defaults.object(forKey: "td.haptics") as? Bool ?? true
        self.preferBuiltInMic = defaults.object(forKey: "td.preferBuiltInMic") as? Bool ?? true
        self.themeMode = defaults.string(forKey: "td.themeMode").flatMap(AppThemeMode.init(rawValue:)) ?? .dark

        let checkpointStore = MeetingReportCheckpointStore()
        history.reconcileOrphanedGeneratingReports { rec in
            checkpointStore.peekSummary(recordID: rec.id, expectedRevision: rec.effectiveSourceRevision) != nil
        }

        if let latest = history.records.first(where: { $0.kind == .dictation }) {
            self.transcript = latest.text
            self.translatedTranscript = latest.translatedText ?? ""
            self.activeRecordID = latest.id
            self.activeAudioFilename = latest.audioFilename
            self.lastResolvedLanguage = latest.languageCode
            self.lastEngineUsed = latest.engineUsed
            self.lastProcessingSeconds = latest.processingSeconds
            self.lastAudioSeconds = latest.audioDurationSeconds
        }

        recorder.onLevelUpdate = { [weak self] level in
            Task { @MainActor [weak self] in
                guard let self,
                      self.phase == .recording,
                      UIApplication.shared.applicationState == .active else { return }
                self.pushLevel(level)
            }
        }
        recorder.onSamplesChunk = { [weak self] chunk in
            self?.enqueueLiveAudioChunk(chunk)
        }
        recorder.onInterruption = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.phase == .recording else { return }
                await self.stopAndTranscribe()
            }
        }
        playback.onWillStartPlayback = { [weak self] in
            self?.speechReadout.stop()
        }
        speechReadout.onWillStartSpeaking = { [weak self] in
            self?.playback.stop()
        }
    }

    var canSwapLanguages: Bool {
        guard translationTarget.isEnabled else { return false }
        if selectedLanguage != .auto {
            return selectedLanguage.rawValue != translationTarget.rawValue
        }
        if let resolved = activeSourceCodeForTranslation {
            return resolved != translationTarget.rawValue
        }
        return false
    }

    var activeSourceCodeForTranslation: String? {
        if phase == .recording, let detected = liveDetectedLanguage {
            return detected
        }
        if selectedLanguage != .auto {
            return selectedLanguage.rawValue
        }
        if let last = lastResolvedLanguage {
            return last
        }
        return effectiveFallbackLanguageCode()
    }

    var liveCombinedCurrentUtterance: String {
        let c = liveCommittedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let p = livePartialText.trimmingCharacters(in: .whitespacesAndNewlines)
        if c.isEmpty { return p }
        if p.isEmpty { return c }
        let code = liveDetectedLanguage ?? effectiveFallbackLanguageCode()
        let sep = TinyASRFormatter.isSpacelessLanguage(code) ? "" : " "
        return c + sep + p
    }

    var effectiveLiveCommittedDisplay: String {
        liveCommittedText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var livePreviewFullTranscript: String {
        let current = liveCombinedCurrentUtterance
        guard !liveBaseTranscript.isEmpty else { return current }
        guard !current.isEmpty else { return liveBaseTranscript }
        return liveBaseTranscript + Continuation.join(liveBaseTranscript, current)
    }

    func onAppAppear() {
        prewarmSelectedModel()
        refreshAppleSpeechStatus()
        refreshTranslationAvailability()
        refreshContextualRefinerAvailability()
        refreshSavedAudioStorage()
    }

    func onReturnToForeground() {
        if phase == .recording, let start = recordingStartDate {
            recordingElapsed = Date().timeIntervalSince(start)
        }
        if let pending = pendingClipboardText {
            pendingClipboardText = nil
            copyText(pending, banner: translationTarget.isEnabled && autoCopyTarget == .translationWhenActive ? L10n.tr("banner.translation_copied") : L10n.tr("banner.copied"))
        }
        refreshAppleSpeechStatus()
        refreshTranslationAvailability()
        refreshContextualRefinerAvailability()
        refreshSavedAudioStorage()
    }

    func refreshSavedAudioStorage() {
        savedAudioBytes = AudioStorage.totalStorageBytes()
    }

    func clearAllSavedAudio() {
        playback.stop()
        history.clearAudioOnly()
        activeAudioFilename = nil
        refreshSavedAudioStorage()
        showFeedback(L10n.tr("feedback.audio_cleared"))
    }

    func refreshContextualRefinerAvailability() {
        let code = activeSourceCodeForTranslation ?? effectiveFallbackLanguageCode()
        contextualRefinerAvailability = contextualRefiner.availability(for: code)
    }

    func prewarmSelectedModel() {
        let lang = selectedLanguage
        Task.detached(priority: .utility) { [engine] in
            try? await engine.prewarm(language: lang)
        }
    }

    func swapLanguages() {
        guard let targetAsSource = translationTarget.asDictationLanguage else { return }
        let currentSourceCode = selectedLanguage == .auto
            ? (lastResolvedLanguage ?? effectiveFallbackLanguageCode())
            : selectedLanguage.rawValue
        guard let nextTarget = TranslationTarget(rawValue: currentSourceCode),
              targetAsSource.rawValue != nextTarget.rawValue else { return }

        selectedLanguage = targetAsSource
        translationTarget = nextTarget
        cues.notifySuccess(hapticsEnabled: hapticsEnabled)
    }

    // MARK: - Translation Availability & Downloads

    private func handleTranslationTargetChanged() {
        translationCoordinator.reset()
        if !translationTarget.isEnabled {
            translationPackStatus = .inactive
            translatedTranscript = ""
            isTranslating = false
            return
        }
        refreshTranslationAvailability(andRetranslateExisting: true)
    }

    func refreshTranslationAvailability(andRetranslateExisting: Bool = false) {
        guard let targetCode = translationTarget.languageCode else {
            translationPackStatus = .inactive
            return
        }
        let sourceCode = activeSourceCodeForTranslation ?? effectiveFallbackLanguageCode()
        if sourceCode.lowercased() == targetCode.lowercased() {
            translationPackStatus = .sameLanguage
            return
        }

        translationPackStatus = .checking
        Task {
            let status = await translationCoordinator.checkAvailability(from: sourceCode, to: targetCode)
            guard self.translationTarget.languageCode == targetCode,
                  (self.activeSourceCodeForTranslation ?? self.effectiveFallbackLanguageCode()).lowercased() == sourceCode.lowercased() else {
                return
            }
            self.translationPackStatus = status
            if status == .installed {
                if self.phase == .recording {
                    self.triggerLiveTranslationIfReady(sourceCode: sourceCode, immediate: true)
                } else if andRetranslateExisting && self.phase == .idle {
                    await self.retranslateCurrentTranscript()
                }
            }
        }
    }

    func requestTranslationPackDownload() {
        guard let targetCode = translationTarget.languageCode else { return }
        let sourceCode = activeSourceCodeForTranslation ?? effectiveFallbackLanguageCode()
        guard sourceCode.lowercased() != targetCode.lowercased() else { return }

        translationDownloadConfiguration = TranslationSession.Configuration(
            source: Locale.Language(identifier: sourceCode),
            target: Locale.Language(identifier: targetCode)
        )
    }

    func completeTranslationPackDownload(session: TranslationSession) async {
        defer { translationDownloadConfiguration = nil }
        do {
            try await session.prepareTranslation()
            await translator.invalidateCache()
            refreshTranslationAvailability(andRetranslateExisting: true)
            showFeedback(L10n.tr("feedback.translation_pack_installed"))
            cues.notifySuccess(hapticsEnabled: hapticsEnabled)
        } catch {
            refreshTranslationAvailability()
        }
    }

    func retranslateCurrentTranscript() async {
        guard let targetCode = translationTarget.languageCode else {
            translatedTranscript = ""
            return
        }
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            translatedTranscript = ""
            return
        }
        let sourceCode = activeSourceCodeForTranslation ?? effectiveFallbackLanguageCode()
        guard sourceCode.lowercased() != targetCode.lowercased() else {
            translationPackStatus = .sameLanguage
            translatedTranscript = ""
            return
        }

        // Capture document identity & revision BEFORE awaiting so an in-flight translation
        // can never overwrite a different history record if the user switched documents.
        let capturedRecordID = activeRecordID
        let capturedRevision = editRevision

        let status = await translationCoordinator.checkAvailability(from: sourceCode, to: targetCode)
        guard activeRecordID == capturedRecordID,
              editRevision == capturedRevision,
              translationTarget.languageCode == targetCode else { return }
        translationPackStatus = status
        guard status == .installed else { return }

        isTranslating = true
        defer { isTranslating = false }
        if let result = try? await translationCoordinator.translateFinal(text: trimmed, from: sourceCode, to: targetCode) {
            guard activeRecordID == capturedRecordID,
                  editRevision == capturedRevision,
                  translationTarget.languageCode == targetCode else { return }
            translatedTranscript = result
            if let capturedRecordID {
                history.update(id: capturedRecordID, text: trimmed, translatedText: result, targetLanguageCode: targetCode)
            }
        }
    }

    // MARK: - Apple Speech Status

    func refreshAppleSpeechStatus() {
        let code = effectiveFallbackLanguageCode()
        Task {
            if #available(iOS 26.0, *) {
                let installed = await AppleSpeechEngine.installedLocale(for: code) != nil
                self.appleSpeechAssetInstalled = installed
            } else {
                self.appleSpeechAssetInstalled = false
            }
        }
    }

    func downloadAppleSpeechAsset() {
        let code = effectiveFallbackLanguageCode()
        guard !appleSpeechDownloading else { return }
        appleSpeechDownloading = true
        feedbackMessage = nil
        Task {
            defer { self.appleSpeechDownloading = false }
            do {
                if #available(iOS 26.0, *) {
                    _ = try await AppleSpeechEngine.installAsset(for: code)
                    self.appleSpeechAssetInstalled = true
                    self.showFeedback(L10n.tr("feedback.apple_speech_installed", code.uppercased()))
                }
            } catch {
                self.phase = .error(error.localizedDescription)
            }
        }
    }

    private func effectiveFallbackLanguageCode() -> String {
        switch selectedLanguage {
        case .auto:
            let preferred = Locale.preferredLanguages.first?.prefix(2).lowercased() ?? "fr"
            return preferred == "en" ? "en" : "fr"
        default:
            return selectedLanguage.rawValue
        }
    }

    // MARK: - Background Execution Safety

    private func beginBackgroundTranscriptionTask() {
        endBackgroundTranscriptionTask()
        transcriptionBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Vokel.Transcribe") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endBackgroundTranscriptionTask()
            }
        }
    }

    private func endBackgroundTranscriptionTask() {
        guard transcriptionBackgroundTask != .invalid else { return }
        let id = transcriptionBackgroundTask
        transcriptionBackgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    // MARK: - Recording & Real-time Streaming Lifecycle

    func toggleRecording() async {
        switch phase {
        case .recording:
            await stopAndTranscribe()
        case .idle, .error:
            await startRecording()
        case .starting, .stopping, .loadingModel, .transcribing:
            break
        }
    }

    func startRecordingIfIdle() async {
        if case .idle = phase {
            await startRecording()
        } else if case .error = phase {
            await startRecording()
        }
    }

    private nonisolated func enqueueLiveAudioChunk(_ chunk: [Float]) {
        Task { @MainActor [weak self] in
            self?.audioChunkContinuation?.yield(chunk)
        }
    }

    func startRecording() async {
        guard !MeetingController.shared.isBusyStartingOrActive else { return }
        guard !isTranscribingImportedAudio && !MeetingController.shared.isRetranscribingAudio else {
            showFeedback(L10n.tr("diarization.error.asr_busy"))
            return
        }
        guard phase == .idle || { if case .error = phase { return true } else { return false } }() else { return }

        // Transition immediately to `.starting` BEFORE any await to block concurrent starts/Action Button double-taps.
        sessionGeneration &+= 1
        let gen = sessionGeneration
        phase = .starting

        playback.stop()
        speechReadout.stop()
        if KeyboardSessionServer.shared.isActiveOrArming {
            await KeyboardSessionServer.shared.disarmSession()
        }
        feedbackMessage = nil
        suggestedTerms = []
        lastContextualChanges = []
        preRefinementTranscript = nil
        translationCoordinator.reset()
        lastLiveCommitTranslationSource = ""

        let granted = await AudioRecorder.ensureMicrophonePermission()
        guard sessionGeneration == gen else { return }
        microphonePermissionDenied = !granted
        guard granted else {
            cues.play(.error, soundEnabled: soundsEnabled, hapticsEnabled: hapticsEnabled)
            phase = .error(RecorderError.permissionDenied.localizedDescription)
            return
        }

        // Preserve base transcript if continuing back-to-back dictation
        if continuationEnabled,
           !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           continuation.join(revision: editRevision, next: "a") != nil {
            liveBaseTranscript = transcript
        } else {
            liveBaseTranscript = ""
            if translationTarget.isEnabled {
                translatedTranscript = ""
            }
        }
        liveCommittedText = ""
        livePartialText = ""
        liveDetectedLanguage = selectedLanguage == .auto ? nil : selectedLanguage.rawValue
        liveEngineName = nil

        // Create the bounded streaming pipe BEFORE opening the microphone so early syllables are buffered
        // immediately while TinyASR initializes off the main thread (never delaying mic open on cold Action Button launch).
        var liveStream: AsyncStream<[Float]>?
        if liveStreamingEnabled {
            let (stream, cont) = AsyncStream.makeStream(of: [Float].self, bufferingPolicy: .bufferingNewest(400))
            audioChunkContinuation = cont
            liveStream = stream
        }

        do {
            try await recorder.start(preferBuiltInMic: preferBuiltInMic)
            guard sessionGeneration == gen else {
                _ = await recorder.stop()
                audioChunkContinuation?.finish()
                audioChunkContinuation = nil
                return
            }
            cues.play(.start, soundEnabled: soundsEnabled, hapticsEnabled: hapticsEnabled)
            audioLevels = Array(repeating: 0.08, count: 7)
            recordingStartDate = Date()
            recordingElapsed = 0
            phase = .recording
            startElapsedTimer()

            if let stream = liveStream {
                startLiveStreamingPipeline(stream: stream, generation: gen)
            }
        } catch {
            audioChunkContinuation?.finish()
            audioChunkContinuation = nil
            await tearDownLiveStreaming(cancel: true)
            guard sessionGeneration == gen else { return }
            cues.play(.error, soundEnabled: soundsEnabled, hapticsEnabled: hapticsEnabled)
            phase = .error(error.localizedDescription)
        }
    }

    private func startLiveStreamingPipeline(stream: AsyncStream<[Float]>, generation gen: UInt64) {
        let chosenLang = selectedLanguage
        let chosenEngine = selectedEngine
        let fallbackCode = effectiveFallbackLanguageCode()
        let contextBefore = continuationEnabled ? liveBaseTranscript : nil
        let hints = vocabulary.hints(for: chosenLang == .auto ? fallbackCode : chosenLang.rawValue, context: contextBefore ?? "")
        let engineRef = engine

        liveSessionActive = true
        liveEngineName = chosenEngine.rawValue

        liveStreamTask = Task.detached(priority: .userInitiated) { [weak self] in
            // Try live Apple Speech progressive session if explicitly selected and language is fixed + installed
            if chosenEngine == .appleSpeech, chosenLang != .auto, #available(iOS 26.0, *) {
                if let appleSession = try? await AppleSpeechLiveSession.start(
                    languageCode: chosenLang.rawValue,
                    terms: hints,
                    onUpdate: { [weak self] update in
                        Task { @MainActor [weak self] in
                            guard let self, self.sessionGeneration == gen else { return }
                            self.handleLiveTranscriptUpdate(update, engineName: SpeechEngineChoice.appleSpeech.rawValue)
                        }
                    }
                ) {
                    await MainActor.run { [weak self] in
                        guard let self, self.sessionGeneration == gen else { return }
                        self.activeAppleLiveSession = appleSession
                        self.liveEngineName = SpeechEngineChoice.appleSpeech.rawValue
                    }
                    for await chunk in stream {
                        if Task.isCancelled { break }
                        await appleSession.push(chunk)
                    }
                    return
                }
            }

            // Default & fallback: TinyASR live streaming session with continuous beam refinement
            await MainActor.run { [weak self] in
                guard let self, self.sessionGeneration == gen else { return }
                self.liveEngineName = SpeechEngineChoice.tinyASR.rawValue
            }
            do {
                let lockedLang = try await engineRef.startLiveSession(
                    language: chosenLang,
                    autoFallbackCode: fallbackCode,
                    contextText: contextBefore,
                    vocabulary: hints
                )
                if let lockedLang {
                    await MainActor.run { [weak self] in
                        guard let self, self.sessionGeneration == gen else { return }
                        self.liveDetectedLanguage = lockedLang
                    }
                }
                for await chunk in stream {
                    if Task.isCancelled { break }
                    if let update = try await engineRef.pushLiveAudio(chunk) {
                        await MainActor.run { [weak self] in
                            guard let self, self.sessionGeneration == gen else { return }
                            self.handleLiveTranscriptUpdate(update, engineName: SpeechEngineChoice.tinyASR.rawValue)
                        }
                    }
                }
            } catch {
                // If live init fails, stopAndTranscribe still has full captured audio fallback.
            }
        }
    }

    private func handleLiveTranscriptUpdate(_ update: LiveTranscriptUpdate, engineName: String) {
        guard phase == .recording else { return }

        let langChanged = liveDetectedLanguage != update.resolvedLanguage
        liveDetectedLanguage = update.resolvedLanguage
        liveEngineName = engineName
        liveCommittedText = update.committedText
        livePartialText = update.partialText

        if langChanged && translationTarget.isEnabled {
            refreshTranslationAvailability()
        }

        // Real-time translation with continuous improvement
        triggerLiveTranslationIfReady(
            sourceCode: update.resolvedLanguage,
            immediate: update.didRefineCommit
        )
    }

    private func triggerLiveTranslationIfReady(sourceCode: String, immediate didRefineCommit: Bool) {
        guard phase == .recording else { return }
        guard let targetCode = translationTarget.languageCode else { return }
        if sourceCode.lowercased() == targetCode.lowercased() {
            translationPackStatus = .sameLanguage
            isTranslating = false
            return
        }
        guard translationPackStatus == .installed else { return }

        let fullPreview = livePreviewFullTranscript
        guard !fullPreview.isEmpty else { return }

        let immediate = didRefineCommit && (fullPreview != lastLiveCommitTranslationSource)
        if immediate {
            lastLiveCommitTranslationSource = fullPreview
        }
        translationCoordinator.scheduleLiveTranslation(
            text: fullPreview,
            from: sourceCode,
            to: targetCode,
            immediate: immediate,
            onBusyChange: { [weak self] busy in
                guard let self, self.phase == .recording else { return }
                self.isTranslating = busy
            },
            onResult: { [weak self] translated in
                guard let self, self.phase == .recording else { return }
                self.translatedTranscript = translated
            }
        )
    }

    private func tearDownLiveStreaming(cancel: Bool) async {
        audioChunkContinuation?.finish()
        audioChunkContinuation = nil
        if cancel {
            liveStreamTask?.cancel()
            await liveStreamTask?.value
            liveStreamTask = nil
            if let apple = activeAppleLiveSession {
                await apple.cancel()
                activeAppleLiveSession = nil
            }
            await engine.cancelLiveSession()
        } else {
            await liveStreamTask?.value
            liveStreamTask = nil
        }
        liveSessionActive = false
    }

    func cancelRecording() {
        guard phase == .recording || phase == .starting else { return }
        sessionGeneration &+= 1
        let gen = sessionGeneration
        phase = .stopping
        stopElapsedTimer()
        audioLevels = Array(repeating: 0, count: 7)
        recordingElapsed = 0
        liveCommittedText = ""
        livePartialText = ""
        liveBaseTranscript = ""
        translationCoordinator.reset()
        isTranslating = false
        cues.play(.cancel, soundEnabled: soundsEnabled, hapticsEnabled: hapticsEnabled)
        Task { [weak self, recorder] in
            _ = await recorder.stop()
            await self?.tearDownLiveStreaming(cancel: true)
            await MainActor.run { [weak self] in
                guard let self, self.sessionGeneration == gen else { return }
                self.phase = .idle
            }
        }
    }

    func stopAndTranscribe() async {
        guard phase == .recording else { return }
        let gen = sessionGeneration
        phase = .stopping
        beginBackgroundTranscriptionTask()
        defer { endBackgroundTranscriptionTask() }

        stopElapsedTimer()
        let samples = await recorder.stop()
        guard sessionGeneration == gen else { return }
        let audioSeconds = Double(samples.count) / 16_000.0
        audioLevels = Array(repeating: 0, count: 7)
        cues.play(.stop, soundEnabled: soundsEnabled, hapticsEnabled: hapticsEnabled)

        guard samples.count >= 1600 else {
            await tearDownLiveStreaming(cancel: true)
            liveCommittedText = ""
            livePartialText = ""
            phase = .idle
            showFeedback(L10n.tr("feedback.too_short"))
            return
        }

        phase = .transcribing
        let chosenLang = selectedLanguage
        let chosenEngine = selectedEngine
        let contextBefore = continuationEnabled ? liveBaseTranscript : nil
        let fallbackCode = effectiveFallbackLanguageCode()

        do {
            let started = CFAbsoluteTimeGetCurrent()
            var recognizedText = ""
            var resolvedCode = liveDetectedLanguage ?? (chosenLang == .auto ? fallbackCode : chosenLang.rawValue)
            var engineLabel = liveEngineName ?? chosenEngine.rawValue

            if liveSessionActive {
                // Drain remaining FIFO chunks before finalizing
                await tearDownLiveStreaming(cancel: false)

                if let appleLive = activeAppleLiveSession {
                    activeAppleLiveSession = nil
                    if let text = try? await appleLive.finish(), !text.isEmpty {
                        recognizedText = text
                        engineLabel = SpeechEngineChoice.appleSpeech.rawValue
                    }
                } else {
                    let hints = vocabulary.hints(for: resolvedCode, context: contextBefore ?? "")
                    let result = try await engine.finishLiveSession(
                        allCapturedSamples: samples,
                        language: chosenLang,
                        autoFallbackCode: fallbackCode,
                        contextText: contextBefore,
                        vocabulary: hints
                    )
                    recognizedText = result.text
                    resolvedCode = result.resolvedLanguage
                    engineLabel = SpeechEngineChoice.tinyASR.rawValue
                }
            }

            // Fallback when streaming disabled or Apple Speech returned empty
            if recognizedText.isEmpty {
                if chosenEngine == .appleSpeech, #available(iOS 26.0, *) {
                    if chosenLang == .auto {
                        let detected = try await engine.detectLanguage(samples: samples, candidates: "fr,en", fallback: fallbackCode)
                        resolvedCode = detected.code
                    }
                    let hints = vocabulary.hints(for: resolvedCode, context: contextBefore ?? "")
                    if let appleText = try? await AppleSpeechEngine.transcribe(samples, languageCode: resolvedCode, terms: hints),
                       !appleText.isEmpty {
                        recognizedText = appleText
                        engineLabel = SpeechEngineChoice.appleSpeech.rawValue
                    }
                }
                if recognizedText.isEmpty {
                    let hintsLang = chosenLang == .auto ? fallbackCode : chosenLang.rawValue
                    let hints = vocabulary.hints(for: hintsLang, context: contextBefore ?? "")
                    let result = try await engine.transcribe(
                        samples: samples,
                        language: chosenLang,
                        autoFallbackCode: fallbackCode,
                        contextText: contextBefore,
                        vocabulary: hints
                    )
                    recognizedText = result.text
                    resolvedCode = result.resolvedLanguage
                    engineLabel = SpeechEngineChoice.tinyASR.rawValue
                }
            }

            liveCommittedText = ""
            livePartialText = ""
            liveBaseTranscript = ""

            let elapsed = CFAbsoluteTimeGetCurrent() - started
            guard !recognizedText.isEmpty else {
                phase = .idle
                showFeedback(L10n.tr("feedback.no_speech"))
                return
            }

            let rawFinalTranscript = buildFinalTranscript(newText: recognizedText)
            var finalTranscript = rawFinalTranscript

            // Persist raw ASR transcript & audio FIRST so a background task expiration or LLM delay never loses speech.
            let persistedRecordID = await commitFinalState(
                finalTranscript: rawFinalTranscript,
                capturedSamples: samples,
                languageCode: resolvedCode,
                engineUsed: engineLabel,
                audioSeconds: audioSeconds,
                processingSeconds: elapsed,
                translatedText: nil,
                targetLanguageCode: nil,
                triggerAutoCopy: false
            )

            // Optional domain-neutral on-device contextual refinement (strict phonetic guard, reversible)
            if contextualRefinementEnabled {
                isRefiningContext = true
                let hints = vocabulary.hints(for: resolvedCode, context: rawFinalTranscript)
                let outcome = await contextualRefiner.refine(
                    text: rawFinalTranscript,
                    languageCode: resolvedCode,
                    vocabulary: hints
                )
                isRefiningContext = false
                if outcome.didChange {
                    preRefinementTranscript = rawFinalTranscript
                    lastContextualChanges = outcome.changes
                    finalTranscript = outcome.text
                    isProgrammaticEdit = true
                    transcript = finalTranscript
                    isProgrammaticEdit = false
                    lastInsertedText = finalTranscript
                    continuation.record(revision: editRevision, inserted: finalTranscript)
                    history.update(id: persistedRecordID, text: finalTranscript)
                }
            }

            // Final coherent translation pass over the complete refined transcript
            var finalTranslation: String? = nil
            if let targetCode = translationTarget.languageCode {
                if resolvedCode.lowercased() == targetCode.lowercased() {
                    translationPackStatus = .sameLanguage
                    translatedTranscript = ""
                } else {
                    let status = await translationCoordinator.checkAvailability(from: resolvedCode, to: targetCode)
                    translationPackStatus = status
                    if status == .installed {
                        isTranslating = true
                        if let translated = try? await translationCoordinator.translateFinal(
                            text: finalTranscript,
                            from: resolvedCode,
                            to: targetCode
                        ), !translated.isEmpty {
                            finalTranslation = translated
                            translatedTranscript = translated
                            history.update(
                                id: persistedRecordID,
                                text: finalTranscript,
                                translatedText: translated,
                                targetLanguageCode: targetCode
                            )
                        }
                        isTranslating = false
                    }
                }
            } else {
                translatedTranscript = ""
            }

            if autoCopy {
                let useTranslation = (autoCopyTarget == .translationWhenActive)
                let textToCopy = (useTranslation ? finalTranslation : nil) ?? finalTranscript
                let banner = (useTranslation && finalTranslation != nil)
                    ? L10n.tr("banner.translation_copied")
                    : L10n.tr("banner.copied")
                if UIApplication.shared.applicationState == .active {
                    copyText(textToCopy, banner: banner)
                } else {
                    UIPasteboard.general.string = textToCopy
                    pendingClipboardText = textToCopy
                }
            }

            phase = .idle
            cues.notifySuccess(hapticsEnabled: hapticsEnabled)
            KeyboardSessionServer.shared.syncSharedSessionMetadata(lastText: finalTranslation ?? finalTranscript)

            if autoSpeakTranslation,
               let spokenTranslation = finalTranslation,
               !spokenTranslation.isEmpty,
               let targetCode = translationTarget.languageCode,
               UIApplication.shared.applicationState == .active {
                speechReadout.speak(
                    text: spokenTranslation,
                    languageCode: targetCode,
                    sourceID: "dictate.translation",
                    rate: speechRatePreset.rateValue
                )
            }
        } catch {
            liveCommittedText = ""
            livePartialText = ""
            liveBaseTranscript = ""
            isTranslating = false
            cues.play(.error, soundEnabled: soundsEnabled, hapticsEnabled: hapticsEnabled)
            phase = .error(error.localizedDescription)
        }
    }

    private func buildFinalTranscript(newText: String) -> String {
        if continuationEnabled,
           !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let joinedSuffix = continuation.join(revision: editRevision, next: newText) {
            return transcript + joinedSuffix
        }
        return newText
    }

    @discardableResult
    private func commitFinalState(
        finalTranscript: String,
        capturedSamples: [Float],
        languageCode: String,
        engineUsed: String,
        audioSeconds: Double,
        processingSeconds: Double,
        translatedText: String?,
        targetLanguageCode: String?,
        triggerAutoCopy: Bool = true
    ) async -> UUID {
        let wasAppending = continuationEnabled
            && !transcript.isEmpty
            && finalTranscript.count > transcript.count
            && finalTranscript.hasPrefix(transcript)

        isProgrammaticEdit = true
        transcript = finalTranscript
        isProgrammaticEdit = false

        lastInsertedText = finalTranscript
        lastResolvedLanguage = languageCode
        lastEngineUsed = engineUsed
        lastAudioSeconds = audioSeconds
        lastProcessingSeconds = processingSeconds
        continuation.record(revision: editRevision, inserted: finalTranscript)

        let recordID: UUID
        if let existingID = activeRecordID, wasAppending, let existing = history.record(for: existingID) {
            recordID = existingID
            let existingFilename = existing.audioFilename
            let shouldSaveAudio = saveAudioEnabled && !capturedSamples.isEmpty
            let savedFile: String?
            if shouldSaveAudio {
                savedFile = await Task.detached(priority: .userInitiated) {
                    try? AudioStorage.saveM4A(
                        samples: capturedSamples,
                        recordID: existingID,
                        appendingToExistingFilename: existingFilename
                    )
                }.value ?? existingFilename
            } else {
                savedFile = existingFilename
            }
            activeAudioFilename = savedFile
            history.update(
                id: existingID,
                text: finalTranscript,
                translatedText: translatedText,
                targetLanguageCode: targetLanguageCode,
                audioFilename: savedFile,
                audioDurationSeconds: existing.audioDurationSeconds + audioSeconds
            )
        } else {
            let newID = UUID()
            recordID = newID
            let shouldSaveAudio = saveAudioEnabled && !capturedSamples.isEmpty
            let savedFile: String?
            if shouldSaveAudio {
                savedFile = await Task.detached(priority: .userInitiated) {
                    try? AudioStorage.saveM4A(samples: capturedSamples, recordID: newID)
                }.value
            } else {
                savedFile = nil
            }
            let record = DictationRecord(
                id: newID,
                text: finalTranscript,
                languageCode: languageCode,
                engineUsed: engineUsed,
                audioDurationSeconds: audioSeconds,
                processingSeconds: processingSeconds,
                translatedText: translatedText,
                targetLanguageCode: targetLanguageCode,
                audioFilename: savedFile
            )
            history.append(record)
            activeRecordID = record.id
            activeAudioFilename = savedFile
        }
        refreshSavedAudioStorage()

        if triggerAutoCopy && autoCopy {
            let useTranslation = (autoCopyTarget == .translationWhenActive)
            let textToCopy = (useTranslation ? translatedText : nil) ?? finalTranscript
            let banner = (useTranslation && translatedText != nil)
                ? L10n.tr("banner.translation_copied")
                : L10n.tr("banner.copied")

            if UIApplication.shared.applicationState == .active {
                copyText(textToCopy, banner: banner)
            } else {
                UIPasteboard.general.string = textToCopy
                pendingClipboardText = textToCopy
            }
        }
        return recordID
    }

    func toggleSpeakCurrentTranslation() {
        let text = translatedTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let targetCode = translationTarget.languageCode else { return }
        speechReadout.toggleSpeak(
            text: text,
            languageCode: targetCode,
            sourceID: "dictate.translation",
            rate: speechRatePreset.rateValue
        )
    }

    func toggleSpeakCurrentTranscript() {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let code = activeSourceCodeForTranslation ?? effectiveFallbackLanguageCode()
        speechReadout.toggleSpeak(
            text: text,
            languageCode: code,
            sourceID: "dictate.transcript",
            rate: speechRatePreset.rateValue
        )
    }

    func toggleSpeak(text: String, languageCode: String, sourceID: String) {
        speechReadout.toggleSpeak(
            text: text,
            languageCode: languageCode,
            sourceID: sourceID,
            rate: speechRatePreset.rateValue
        )
    }

    func startNewDictationSession() {
        playback.stop()
        speechReadout.stop()
        isProgrammaticEdit = true
        transcript = ""
        isProgrammaticEdit = false
        translatedTranscript = ""
        liveBaseTranscript = ""
        liveCommittedText = ""
        livePartialText = ""
        activeRecordID = nil
        activeAudioFilename = nil
        lastInsertedText = nil
        suggestedTerms = []
        lastContextualChanges = []
        preRefinementTranscript = nil
        translationCoordinator.reset()
        continuation.clear()
        editRevision += 1
    }

    func loadHistoryRecord(_ record: DictationRecord) {
        playback.stop()
        speechReadout.stop()
        isProgrammaticEdit = true
        transcript = record.text
        isProgrammaticEdit = false
        translatedTranscript = record.translatedText ?? ""
        activeRecordID = record.id
        activeAudioFilename = record.audioFilename
        lastInsertedText = record.text
        lastResolvedLanguage = record.languageCode
        lastEngineUsed = record.engineUsed
        lastAudioSeconds = record.audioDurationSeconds
        lastProcessingSeconds = record.processingSeconds
        if let targetCode = record.targetLanguageCode,
           let target = TranslationTarget(rawValue: targetCode) {
            translationTarget = target
        }
        suggestedTerms = []
        lastContextualChanges = []
        preRefinementTranscript = nil
        editRevision += 1
        // Restore continuation anchor so "Resume in Dictate" appends cleanly to the loaded record.
        continuation.record(revision: editRevision, inserted: record.text)
    }

    func undoContextualRefinement() {
        guard let original = preRefinementTranscript else { return }
        isProgrammaticEdit = true
        transcript = original
        isProgrammaticEdit = false
        lastInsertedText = original
        preRefinementTranscript = nil
        lastContextualChanges = []
        if let activeID = activeRecordID {
            history.update(id: activeID, text: original)
        }
        showFeedback(L10n.tr("feedback.raw_restored"))
        if translationTarget.isEnabled {
            Task { await self.retranslateCurrentTranscript() }
        } else if autoCopy {
            copyCurrentTranscript(silent: false)
        }
    }

    func dismissContextualChangesBanner() {
        lastContextualChanges = []
    }

    func copyCurrentTranscript(silent: Bool = false) {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if silent {
            UIPasteboard.general.string = trimmed
        } else {
            copyText(trimmed, banner: L10n.tr("banner.transcript_copied"))
        }
    }

    func copyCurrentTranslation() {
        let trimmed = translatedTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        copyText(trimmed, banner: L10n.tr("banner.translation_copied"))
    }

    func copyText(_ text: String, banner: String? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        UIPasteboard.general.string = trimmed
        cues.notifySuccess(hapticsEnabled: hapticsEnabled)
        if let banner {
            copiedBannerText = banner
            bannerTask?.cancel()
            bannerTask = Task {
                try? await Task.sleep(for: .seconds(2.2))
                guard !Task.isCancelled else { return }
                self.copiedBannerText = nil
            }
        }
    }

    /// Synchronizes the active Dictate editor buffer if its backing history record was updated
    /// externally (e.g. post-meeting refined re-transcription or transcript restore), preventing
    /// stale debounced edits or in-flight translations from overwriting the updated transcript.
    func syncActiveRecordAfterExternalUpdate(recordID: UUID) {
        guard activeRecordID == recordID, let updated = history.record(for: recordID) else { return }
        editPersistTask?.cancel()
        retranslateTask?.cancel()
        editRevision += 1
        continuation.clear()
        isProgrammaticEdit = true
        transcript = updated.text
        translatedTranscript = updated.translatedText ?? ""
        isProgrammaticEdit = false
    }

    func userDidEditTranscript(_ updated: String) {
        guard !isProgrammaticEdit else { return }
        editRevision += 1
        continuation.clear()
        lastContextualChanges = []
        preRefinementTranscript = nil
        let clearStaleTranslation = !translationTarget.isEnabled
        if clearStaleTranslation {
            translatedTranscript = ""
        }
        if let activeID = activeRecordID {
            let capturedRev = editRevision
            editPersistTask?.cancel()
            editPersistTask = Task {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled, self.activeRecordID == activeID, self.editRevision == capturedRev else { return }
                self.history.update(id: activeID, text: updated, clearTranslation: clearStaleTranslation)
            }
        }

        // Re-translate automatically when user edits the transcript
        if translationTarget.isEnabled {
            retranslateTask?.cancel()
            retranslateTask = Task {
                try? await Task.sleep(for: .milliseconds(550))
                guard !Task.isCancelled else { return }
                await self.retranslateCurrentTranscript()
            }
        }

        guard vocabulary.learningEnabled, let original = lastInsertedText else {
            suggestedTerms = []
            return
        }
        editDebounceTask?.cancel()
        editDebounceTask = Task {
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            let found = VocabularyStore.changes(original: original, edited: updated)
            self.suggestedTerms = found.filter { change in
                self.vocabulary.entries[change.term.lowercased()]?.manual != true
            }
        }
    }

    func acceptSuggestedTerm(_ change: VocabularyStore.Change) {
        do {
            try vocabulary.addManual(change.term)
            suggestedTerms.removeAll { $0.term.lowercased() == change.term.lowercased() }
            showFeedback(L10n.tr("feedback.term_added", change.term))
            cues.notifySuccess(hapticsEnabled: hapticsEnabled)
        } catch {
            showFeedback(error.localizedDescription)
        }
    }

    func dismissSuggestedTerm(_ change: VocabularyStore.Change) {
        suggestedTerms.removeAll { $0.term.lowercased() == change.term.lowercased() }
    }

    private var isLiveCaptureActive: Bool {
        phase == .recording || phase == .starting || MeetingController.shared.isActive
    }

    private static func isDirectChildOfAppInbox(_ url: URL) -> Bool {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return false
        }
        guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
            return false
        }
        let inboxDir = docs.appendingPathComponent("Inbox", isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        let parentDir = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        return parentDir == inboxDir
    }

    func handleIncomingURL(_ url: URL) {
        if url.isFileURL {
            enqueueIncomingFileURL(url)
            return
        }
        handleDeepLink(url)
    }

    private func enqueueIncomingFileURL(_ url: URL) {
        let key = url.standardizedFileURL.path
        guard activeIncomingURLKeys.insert(key).inserted else { return }
        incomingImportQueue.append(url)
        if incomingQueueTask == nil {
            incomingQueueTask = Task { [weak self] in
                await self?.drainIncomingImportQueue()
            }
        }
    }

    private func drainIncomingImportQueue() async {
        isImportingExternalFile = true
        defer {
            isImportingExternalFile = false
            incomingQueueTask = nil
        }

        while !incomingImportQueue.isEmpty {
            let url = incomingImportQueue.removeFirst()
            let key = url.standardizedFileURL.path
            defer { activeIncomingURLKeys.remove(key) }
            await importIncomingVokelFile(url)
        }
    }

    private func importIncomingVokelFile(_ url: URL) async {
        let isInboxCopy = Self.isDirectChildOfAppInbox(url)
        guard url.pathExtension.lowercased() == "vokel" else {
            if isInboxCopy {
                try? FileManager.default.removeItem(at: url)
            }
            importErrorMessage = VokelTransferError.invalidMagic.localizedDescription
            return
        }

        do {
            let record = try await importVokelPackage(from: url, cleanupInboxCopy: isInboxCopy)
            if isLiveCaptureActive {
                showFeedback(L10n.tr("transfer.toast.imported_in_history", record.displayTitle))
            } else {
                pendingOpenedRecordID = record.id
            }
        } catch {
            importErrorMessage = error.localizedDescription
            if !isLiveCaptureActive {
                cues.play(.error, soundEnabled: soundsEnabled, hapticsEnabled: hapticsEnabled)
            }
        }
    }

    @discardableResult
    func importVokelPackage(from url: URL, cleanupInboxCopy: Bool = false) async throws -> DictationRecord {
        let canCleanupInbox = cleanupInboxCopy && Self.isDirectChildOfAppInbox(url)
        let extracted: DictationRecord
        do {
            extracted = try await Task.detached(priority: .userInitiated) {
                try VokelTransferService.extractPackage(from: url)
            }.value
        } catch let transferErr as VokelTransferError {
            if canCleanupInbox && transferErr.isDeterministicFormatRejection {
                try? FileManager.default.removeItem(at: url)
            }
            throw transferErr
        } catch {
            throw error
        }

        guard history.append(extracted) else {
            AudioStorage.deleteFile(named: extracted.audioFilename)
            let detail = history.lastPersistenceError ?? L10n.tr("transfer.error.unreadable_file")
            throw VokelTransferError.storageWriteFailed(detail)
        }

        if canCleanupInbox {
            try? FileManager.default.removeItem(at: url)
        }
        lastImportedRecordID = extracted.id
        refreshSavedAudioStorage()
        if !isLiveCaptureActive {
            cues.notifySuccess(hapticsEnabled: hapticsEnabled)
        }
        return extracted
    }

    @discardableResult
    func importExternalRecording(
        stagedAudioURL: URL?,
        originalAudioName: String?,
        transcriptText: String,
        kind: RecordingKind,
        title: String?,
        language: DictationLanguage,
        transcribeAudioIfNoTranscript: Bool,
        autoGenerateReport: Bool
    ) async throws -> DictationRecord {
        try Task.checkCancellation()
        let parsed = try await Task.detached(priority: .userInitiated) {
            try VokelTransferService.parseTranscriptText(transcriptText)
        }.value
        try Task.checkCancellation()

        let hasAudio = stagedAudioURL != nil
        let hasTranscript = !parsed.text.isEmpty
        guard hasAudio || hasTranscript else {
            throw VokelTransferError.emptyPackage
        }

        let needsLocalASR = hasAudio && !hasTranscript && transcribeAudioIfNoTranscript
        if needsLocalASR {
            guard !isLiveCaptureActive
                    && !MeetingController.shared.isBusyStartingOrActive
                    && !MeetingController.shared.isRetranscribingAudio
                    && phase == .idle
                    && !KeyboardSessionServer.shared.isActiveOrArming
                    && !isTranscribingImportedAudio else {
                throw VokelTransferError.transcriptionUnavailableDuringRecording
            }
        }

        let newID = UUID()
        var storedAudioFilename: String? = nil
        var probedDuration: Double = 0

        if let stagedAudioURL {
            do {
                let imported = try await Task.detached(priority: .userInitiated) {
                    try AudioStorage.importAudioFile(from: stagedAudioURL, recordID: newID)
                }.value
                storedAudioFilename = imported.filename
                probedDuration = imported.durationSeconds
            } catch is CancellationError {
                AudioStorage.deleteFile(named: "\(newID.uuidString).m4a")
                throw CancellationError()
            } catch let err as NSError where VokelTransferService.isStorageOrDiskError(err) {
                AudioStorage.deleteFile(named: "\(newID.uuidString).m4a")
                throw VokelTransferError.storageWriteFailed(err.localizedDescription)
            } catch {
                AudioStorage.deleteFile(named: "\(newID.uuidString).m4a")
                throw VokelTransferError.unreadableAudio
            }
        }

        var finalText = parsed.text
        var finalSegments = parsed.segments
        let finalMarkers = parsed.markers
        var resolvedLang: String = {
            if language != .auto { return language.rawValue }
            if hasTranscript, let detected = VokelTransferService.detectTranscriptLanguage(for: parsed.text) {
                return detected
            }
            if kind == .meeting {
                return MeetingController.shared.resolvedReportLanguageCode(for: .auto)
            }
            return effectiveFallbackLanguageCode()
        }()
        var engineLabel = L10n.tr("transfer.engine.imported")
        var processingSeconds: Double = 0

        if needsLocalASR, let storedAudioFilename {
            // Re-verify mutual exclusion right before acquiring TinyASR after the audio copy await.
            guard !isLiveCaptureActive
                    && !MeetingController.shared.isBusyStartingOrActive
                    && !MeetingController.shared.isRetranscribingAudio
                    && phase == .idle
                    && !KeyboardSessionServer.shared.isActiveOrArming
                    && !isTranscribingImportedAudio else {
                AudioStorage.deleteFile(named: storedAudioFilename)
                throw VokelTransferError.transcriptionUnavailableDuringRecording
            }

            isTranscribingImportedAudio = true
            defer { isTranscribingImportedAudio = false }

            let storedURL = AudioStorage.fileURL(for: storedAudioFilename)
            let fallbackCode = (kind == .meeting)
                ? MeetingController.shared.resolvedReportLanguageCode(for: .auto)
                : effectiveFallbackLanguageCode()
            let candidateCodes = MeetingController.shared.meetingCandidateLanguages.map(\.rawValue)
            let hints = vocabulary.hints(for: language == .auto ? fallbackCode : language.rawValue)
            do {
                let asrResult = try await engine.transcribeAudioFile(
                    at: storedURL,
                    language: language,
                    candidateCodes: candidateCodes,
                    autoFallbackCode: fallbackCode,
                    vocabulary: hints
                )
                try Task.checkCancellation()
                finalText = asrResult.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !asrResult.segments.isEmpty {
                    finalSegments = asrResult.segments
                }
                resolvedLang = asrResult.resolvedLanguage
                processingSeconds = asrResult.processingSeconds
                engineLabel = SpeechEngineChoice.tinyASR.rawValue
            } catch {
                AudioStorage.deleteFile(named: storedAudioFilename)
                throw error
            }
        }

        let trimmedUserTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let audioStemTitle: String? = {
            guard let originalAudioName, !originalAudioName.isEmpty else { return nil }
            let stem = URL(fileURLWithPath: originalAudioName)
                .deletingPathExtension()
                .lastPathComponent
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return stem.isEmpty ? nil : stem
        }()
        let resolvedTitle = (trimmedUserTitle?.isEmpty == false)
            ? String(trimmedUserTitle!.prefix(VokelTransferService.maxTitleCharacters))
            : (parsed.titleSuggestion ?? audioStemTitle)

        let canGenerateReport = kind == .meeting
            && autoGenerateReport
            && !finalText.isEmpty
            && MeetingController.shared.reportAvailability(
                for: DictationLanguage(rawValue: resolvedLang) ?? .fr
            ).isAvailable

        let record = DictationRecord(
            id: newID,
            createdAt: Date(),
            kind: kind,
            title: resolvedTitle,
            text: finalText,
            languageCode: resolvedLang,
            engineUsed: engineLabel,
            audioDurationSeconds: min(probedDuration, VokelTransferService.maxTimestampSeconds),
            processingSeconds: min(processingSeconds, VokelTransferService.maxTimestampSeconds),
            audioFilename: storedAudioFilename,
            markers: finalMarkers,
            segments: finalSegments,
            meetingReport: nil,
            reportStatus: canGenerateReport ? .generating : MeetingReportStatus.none,
            reportError: nil
        )

        guard history.append(record) else {
            AudioStorage.deleteFile(named: storedAudioFilename)
            let detail = history.lastPersistenceError ?? L10n.tr("transfer.error.unreadable_file")
            throw VokelTransferError.storageWriteFailed(detail)
        }

        lastImportedRecordID = record.id
        refreshSavedAudioStorage()
        if !isLiveCaptureActive {
            cues.notifySuccess(hapticsEnabled: hapticsEnabled)
        }

        if canGenerateReport {
            MeetingController.shared.startReportGeneration(for: record.id)
        }
        return record
    }

    func handleDeepLink(_ url: URL) {
        let scheme = url.scheme?.lowercased()
        guard scheme == "vokel" || scheme == "tinydictate" else { return }
        let action = (url.host ?? url.path).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if action == "dictate" || action == "record" || action == "toggle" {
            if MeetingController.shared.isActive {
                MeetingController.shared.addMarker()
            } else {
                Task { await toggleRecording() }
            }
        } else if action == "keyboard-arm" {
            // Require a valid short-lived one-time Keychain nonce written by VokelKeyboard so untrusted external links
            // can never silently open the microphone or interrupt an active host dictation.
            let nonce = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?
                .first(where: { $0.name == "nonce" })?
                .value
            guard VokelSharedKeychain.consumeValidArmNonce(nonce) else {
                showFeedback(L10n.tr("keyboard.banner.setup_toast"))
                return
            }
            Task {
                let armed = await KeyboardSessionServer.shared.armSession(allowStoppingHostRecording: false)
                if armed {
                    let mins = KeyboardSessionServer.shared.standbyDuration.minutes
                    self.showFeedback(L10n.tr("keyboard.banner.armed_toast_minutes", mins))
                } else if let err = KeyboardSessionServer.shared.lastErrorMessage {
                    self.showFeedback(err)
                }
            }
        } else if action == "keyboard-setup" {
            showFeedback(L10n.tr("keyboard.banner.setup_toast"))
        }
    }

    private func showFeedback(_ message: String) {
        feedbackMessage = message
        Task {
            try? await Task.sleep(for: .seconds(3.0))
            if self.feedbackMessage == message {
                self.feedbackMessage = nil
            }
        }
    }

    private func pushLevel(_ level: Float) {
        var next = audioLevels
        if next.count >= 7 {
            next.removeFirst()
        }
        next.append(max(0.08, level))
        audioLevels = next
    }

    private func startElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let start = self.recordingStartDate else { return }
                self.recordingElapsed = Date().timeIntervalSince(start)
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        recordingStartDate = nil
    }
}
