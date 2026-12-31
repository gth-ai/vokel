import Foundation
import Network
import Observation
import UIKit
import WidgetKit

/// Local-only loopback HTTP/JSON server (`127.0.0.1` + shared Keychain auth token) that powers the
/// `VokelKeyboard` extension so users can dictate offline directly into any iOS/iPadOS app without leaving it.
@MainActor
@Observable
final class KeyboardSessionServer {
    static let shared = KeyboardSessionServer()

    private let recorder = AudioRecorder()
    private let engine = TinyASREngine.shared
    private let cues = SoundCues()
    private let listenerQueue = DispatchQueue(label: "ca.gth.vokel.keyboardServer", qos: .userInitiated)

    // Observable state for Vokel's UI banner & Settings
    private(set) var isArmed = false
    private(set) var status: KeyboardBridgeStatus = .armed
    private(set) var remainingStandbySeconds: Int = 0
    private(set) var recordingElapsedSeconds: Int = 0
    private(set) var liveText: String = ""
    private(set) var lastErrorMessage: String?

    var standbyDuration: KeyboardStandbyDuration = KeyboardStandbyDuration.load() {
        didSet {
            standbyDuration.save()
            if isArmed && status == .armed {
                refreshStandbyDeadline()
            }
        }
    }

    var standbyDurationSeconds: Int { standbyDuration.rawValue }
    let clientHeartbeatTimeoutSeconds: Double = 10.0 // Auto-stop if keyboard disappears / dies mid-recording
    let maxRecordingDurationSeconds: Int = 300     // 5 minutes hard cap per keyboard utterance (bounds RAM)
    let transcribingTimeoutSeconds: Double = 30.0  // Hard cap so stuck ASR/refiner/translator never holds mic forever

    private var listener: NWListener?
    private var listeningPort: UInt16 = 0
    private var authToken: String = ""
    private var armedUntilDate: Date?
    private var standbyTimer: Timer?
    private var sessionGeneration: UInt64 = 0
    private var armGeneration: UInt64 = 0
    private var stateRevision: UInt64 = 0
    private var clearedLastTextRevision: UInt64 = 0
    private var isArming = false
    private var isDisarming = false
    private var liveActivityEnabledForSession = false
    private(set) var activeSessionID: String?
    private var disarmTask: Task<Void, Never>?

    var isActiveOrArming: Bool { isArmed || isArming || isDisarming }

    // Active dictation state driven by VokelKeyboard
    private var pendingStartID: String?
    private var activeDictationID: String?
    private var cancelledDictationIDs: [String: Date] = [:]
    private var activeRecordingLanguage: DictationLanguage = .auto
    private var activeRecordingTarget: TranslationTarget = .off
    private var finalDictationID: String?
    private var finalTextUpdatedAt: Double = 0
    private var levels: [Float] = Array(repeating: 0.08, count: 7)
    private var liveCommitted = ""
    private var livePartial = ""
    private var detectedLanguage: String?
    private var finalText: String?
    private var finalSequence: UInt64 = 0
    private var lastNoticeMessage: String?
    private var activeLanguage: DictationLanguage = .auto
    private var activeTranslationTarget: TranslationTarget = .off
    private var liveStreamTask: Task<Void, Never>?
    private var recordingStartDate: Date?
    private var transcribingStartDate: Date?
    private var lastClientContactDate = Date()

    // Lock-guarded direct AsyncStream relay tagged by capture generation so late buffers can never leak across captures.
    private final class ChunkRelay: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: AsyncStream<[Float]>.Continuation?
        private var activeGeneration: UInt64 = 0

        func yield(_ chunk: [Float], generation: UInt64) {
            guard !chunk.isEmpty else { return }
            lock.lock()
            let cont = (generation == activeGeneration && activeGeneration != 0) ? continuation : nil
            lock.unlock()
            cont?.yield(chunk)
        }

        func replace(_ next: AsyncStream<[Float]>.Continuation?, generation: UInt64) {
            lock.lock()
            let previous = continuation
            continuation = next
            activeGeneration = next == nil ? 0 : generation
            lock.unlock()
            previous?.finish()
        }

        func flushAndFinish(trailing: [Float]) {
            lock.lock()
            let cont = continuation
            continuation = nil
            activeGeneration = 0
            lock.unlock()
            if !trailing.isEmpty {
                cont?.yield(trailing)
            }
            cont?.finish()
        }
    }

    private final class ConnectionLimiter: @unchecked Sendable {
        private let lock = NSLock()
        private let maxCount: Int
        private var count = 0

        init(maxCount: Int) { self.maxCount = maxCount }

        func tryAcquire() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard count < maxCount else { return false }
            count += 1
            return true
        }

        func release() {
            lock.lock()
            if count > 0 { count -= 1 }
            lock.unlock()
        }
    }

    private final class ConnectionTimeout: @unchecked Sendable {
        private let lock = NSLock()
        private var workItem: DispatchWorkItem?

        init(after seconds: TimeInterval, on queue: DispatchQueue, handler: @escaping @Sendable () -> Void) {
            let item = DispatchWorkItem(block: handler)
            self.workItem = item
            queue.asyncAfter(deadline: .now() + seconds, execute: item)
        }

        func cancel() {
            lock.lock()
            let item = workItem
            workItem = nil
            lock.unlock()
            item?.cancel()
        }
    }

    private let chunkRelay = ChunkRelay()
    private let connectionLimiter = ConnectionLimiter(maxCount: 8)

    init() {
        recorder.onLevelUpdate = { [weak self] level in
            Task { @MainActor [weak self] in
                guard let self, self.status == .recording else { return }
                var next = self.levels
                if next.count >= 7 { next.removeFirst() }
                next.append(max(0.08, level))
                self.levels = next
            }
        }
        VokelSharedKeychain.purgeExpiredLastTextIfNeeded()
        recorder.onStandbySamplesChunk = { [weak self] chunk, generation in
            self?.yieldChunkDirectly(chunk, generation: generation)
        }
        recorder.onInterruption = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.status == .recording {
                    _ = await self.handleStopRequest(requestedReason: .interruption, expectedDictationID: nil)
                }
            }
        }
        recorder.onInterruptionEnded = { [weak self] shouldResume in
            Task { @MainActor [weak self] in
                guard let self, self.isArmed, !self.isDisarming, shouldResume else { return }
                do {
                    try await self.recorder.startStandby(preferBuiltInMic: DictationController.shared.preferBuiltInMic)
                    self.lastErrorMessage = nil
                    self.bumpRevision()
                } catch {
                    self.lastErrorMessage = error.localizedDescription
                    self.bumpRevision()
                }
            }
        }
        recorder.onCaptureFailure = { [weak self] detail in
            Task { @MainActor [weak self] in
                guard let self, self.isArmed, !self.isDisarming else { return }
                self.lastErrorMessage = detail
                self.bumpRevision()
                if self.status == .recording {
                    _ = await self.handleStopRequest(requestedReason: .captureFailure, expectedDictationID: nil)
                    self.lastErrorMessage = detail
                    self.bumpRevision()
                }
            }
        }
        recorder.onCaptureStalled = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isArmed, self.status == .recording else { return }
                self.lastNoticeMessage = L10n.tr("meeting.active.audio_reconnecting")
                self.bumpRevision()
            }
        }
    }

    var currentPort: UInt16 { listeningPort }
    var currentAuthToken: String { authToken }

    private nonisolated func yieldChunkDirectly(_ chunk: [Float], generation: UInt64) {
        chunkRelay.yield(chunk, generation: generation)
    }

    private func setActiveChunkContinuation(_ cont: AsyncStream<[Float]>.Continuation?, generation: UInt64) {
        chunkRelay.replace(cont, generation: generation)
    }

    private func flushAndFinishChunkContinuation(trailing: [Float]) {
        chunkRelay.flushAndFinish(trailing: trailing)
    }

    private func bumpRevision() {
        stateRevision &+= 1
    }

    /// Synchronizes theme and optional latest text into the host-owned Shared Keychain session item.
    /// Does NOT overwrite cold keyboard language preferences.
    func syncSharedSessionMetadata(lastText: String? = nil) {
        let theme = DictationController.shared.themeMode.rawValue
        _ = VokelSharedKeychain.updateSession { snap in
            snap.themeMode = theme
            if let lastText {
                let cleaned = KeyboardTextFormatter.inline(lastText)
                if !cleaned.isEmpty {
                    snap.lastText = cleaned
                    snap.lastTextUpdatedAt = Date().timeIntervalSince1970
                }
            }
        }
    }

    func clearSharedLastText() {
        VokelSharedKeychain.clearLastText()
        finalText = nil
        finalDictationID = nil
        finalTextUpdatedAt = 0
        clearedLastTextRevision &+= 1
        bumpRevision()
    }

    func syncPreferencesFromHost(language: DictationLanguage, translationTarget: TranslationTarget) {
        let normalizedTarget = KeyboardTextFormatter.normalizedTranslationTarget(
            sourceCode: language.rawValue,
            targetCode: translationTarget.rawValue
        )
        let targetEnum = TranslationTarget(rawValue: normalizedTarget) ?? .off
        if isArmed && status == .armed {
            activeLanguage = language
            activeTranslationTarget = targetEnum
            bumpRevision()
            syncLiveActivity()
        }
        _ = VokelSharedKeychain.savePreferences(KeyboardSharedPreferences(
            languageCode: language.rawValue,
            translationTargetCode: normalizedTarget,
            updatedAt: Date().timeIntervalSince1970
        ))
    }

    /// Arms the warm background audio session + 127.0.0.1 loopback server idempotently.
    /// Never resets an active `.recording`, `.transcribing`, or pending `/start` session if re-triggered while busy.
    /// When `requireLiveActivity` is `true` (background `AudioRecordingIntent`), aborts cleanly if a Live Activity
    /// cannot be started so iOS never kills an orphaned audio session silently.
    @discardableResult
    func armSession(
        startAudioStandby: Bool = true,
        allowStoppingHostRecording: Bool = true,
        requireLiveActivity: Bool = false
    ) async -> Bool {
        if let pendingDisarm = disarmTask {
            await pendingDisarm.value
        }
        guard !isDisarming else { return false }
        if isArmed && (status == .recording || status == .transcribing || pendingStartID != nil) {
            refreshStandbyDeadline()
            return true
        }
        guard !isArming else { return isArmed }
        isArming = true
        armGeneration &+= 1
        let myArmGen = armGeneration
        let proposedSessionID = UUID().uuidString
        defer { isArming = false }

        VokelSharedKeychain.purgeExpiredLastTextIfNeeded()

        let dictation = DictationController.shared
        guard !MeetingController.shared.isBusyStartingOrActive else {
            lastErrorMessage = L10n.tr("keyboard.error.meeting_active")
            return false
        }
        guard !dictation.isTranscribingImportedAudio && !MeetingController.shared.isRetranscribingAudio else {
            lastErrorMessage = L10n.tr("diarization.error.asr_busy")
            return false
        }

        if dictation.phase == .recording {
            guard allowStoppingHostRecording else {
                lastErrorMessage = L10n.tr("keyboard.error.dictation_busy")
                return false
            }
            await dictation.stopAndTranscribe()
        } else if dictation.phase.isBusy {
            lastErrorMessage = L10n.tr("keyboard.error.dictation_busy")
            return false
        }
        dictation.playback.stop()
        dictation.speechReadout.stop()

        if startAudioStandby {
            let granted = await AudioRecorder.ensureMicrophonePermission()
            guard granted else {
                lastErrorMessage = RecorderError.permissionDenied.localizedDescription
                return false
            }
        }
        guard !isDisarming, disarmTask == nil, armGeneration == myArmGen,
              !MeetingController.shared.isBusyStartingOrActive,
              !MeetingController.shared.isRetranscribingAudio,
              !dictation.isTranscribingImportedAudio,
              !dictation.phase.isBusy else { return false }

        // Preserve host preferences on first arm (when shared prefs have never been saved: updatedAt == 0).
        let storedPrefs = VokelSharedKeychain.loadPreferences()
        let chosenLang: DictationLanguage
        let chosenTarget: TranslationTarget
        if storedPrefs.updatedAt > 0, let parsedLang = DictationLanguage(rawValue: storedPrefs.languageCode) {
            chosenLang = parsedLang
            let norm = KeyboardTextFormatter.normalizedTranslationTarget(
                sourceCode: chosenLang.rawValue,
                targetCode: storedPrefs.translationTargetCode
            )
            chosenTarget = TranslationTarget(rawValue: norm) ?? .off
        } else {
            chosenLang = dictation.selectedLanguage
            let norm = KeyboardTextFormatter.normalizedTranslationTarget(
                sourceCode: chosenLang.rawValue,
                targetCode: dictation.translationTarget.rawValue
            )
            chosenTarget = TranslationTarget(rawValue: norm) ?? .off
            _ = VokelSharedKeychain.savePreferences(KeyboardSharedPreferences(
                languageCode: chosenLang.rawValue,
                translationTargetCode: chosenTarget.rawValue,
                updatedAt: Date().timeIntervalSince1970
            ))
        }

        lastErrorMessage = nil
        lastNoticeMessage = nil
        activeLanguage = chosenLang
        activeTranslationTarget = chosenTarget

        do {
            if listener == nil || listeningPort == 0 || authToken.isEmpty {
                try await startLoopbackListener()
            }
            guard !isDisarming, disarmTask == nil, armGeneration == myArmGen,
                  !MeetingController.shared.isActive, !dictation.phase.isBusy else {
                await disarmSession()
                return false
            }
            // Start the Live Activity right before opening the background audio session so
            // iOS 18+/26 AudioRecordingIntent (Control Center / Action Button) keeps audio alive cleanly.
            if startAudioStandby {
                let provisionalDeadline = Date().addingTimeInterval(TimeInterval(standbyDurationSeconds))
                let activityOK = await KeyboardLiveActivityManager.shared.startOrUpdate(
                    sessionID: proposedSessionID,
                    isRecording: false,
                    armedUntil: provisionalDeadline,
                    languageCode: activeLanguage.rawValue,
                    translationTargetCode: activeTranslationTarget.rawValue
                )
                // Re-verify armGeneration & disarm state immediately after the ActivityKit suspension point
                // BEFORE opening hardware audio so a concurrent disarm can never be overridden.
                guard !isDisarming, disarmTask == nil, armGeneration == myArmGen,
                      !MeetingController.shared.isActive, !dictation.phase.isBusy else {
                    await KeyboardLiveActivityManager.shared.end(sessionID: proposedSessionID)
                    await disarmSession()
                    return false
                }
                if requireLiveActivity && !activityOK {
                    liveActivityEnabledForSession = false
                    lastErrorMessage = L10n.tr("keyboard.error.live_activity_required")
                    await KeyboardLiveActivityManager.shared.end(sessionID: proposedSessionID)
                    await disarmSession()
                    return false
                }
                liveActivityEnabledForSession = activityOK
                try await recorder.startStandby(preferBuiltInMic: dictation.preferBuiltInMic)
                // If disarm ran while startStandby() was executing, explicitly cut audio hardware right away.
                guard !isDisarming, disarmTask == nil, armGeneration == myArmGen,
                      !MeetingController.shared.isActive, !dictation.phase.isBusy else {
                    recorder.cancelStandbyCapture()
                    await recorder.stopStandby()
                    await KeyboardLiveActivityManager.shared.end(sessionID: proposedSessionID)
                    await disarmSession()
                    return false
                }
            } else {
                if requireLiveActivity {
                    lastErrorMessage = L10n.tr("keyboard.error.live_activity_required")
                    await disarmSession()
                    return false
                }
                liveActivityEnabledForSession = false
            }
        } catch {
            liveActivityEnabledForSession = false
            lastErrorMessage = error.localizedDescription
            await KeyboardLiveActivityManager.shared.end(sessionID: proposedSessionID)
            await disarmSession()
            return false
        }

        sessionGeneration &+= 1
        activeSessionID = proposedSessionID
        isArmed = true
        status = .armed
        pendingStartID = nil
        activeDictationID = nil
        transcribingStartDate = nil
        liveText = ""
        liveCommitted = ""
        livePartial = ""
        recordingElapsedSeconds = 0
        levels = Array(repeating: 0.08, count: 7)
        lastClientContactDate = Date()
        bumpRevision()

        let saveStatus = persistKeychainBridgeState()
        if saveStatus != errSecSuccess && VokelSharedKeychain.configuredAccessGroup != nil {
            lastErrorMessage = L10n.tr("keyboard.error.keychain", Int(saveStatus))
            await disarmSession()
            return false
        }

        // Prewarm selected TinyASR model pack in background so first keyboard tap is instantaneous.
        let langToWarm = activeLanguage
        Task.detached(priority: .utility) { [engine] in
            try? await engine.prewarm(language: langToWarm)
        }

        refreshStandbyDeadline()
        startStandbyTimer()
        if startAudioStandby {
            ControlCenter.shared.reloadControls(ofKind: "ca.gth.vokel.controls.keyboard")
        }
        cues.notifySuccess(hapticsEnabled: dictation.hapticsEnabled)
        return true
    }

    func disarmSession() async {
        // Always cancel any in-flight arming attempt immediately.
        armGeneration &+= 1

        if let existing = disarmTask {
            await existing.value
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isDisarming = true
            defer {
                self.isDisarming = false
                self.disarmTask = nil
            }

            // 1. Invalidate auth, listener, and armed state IMMEDIATELY before any await.
            let wasUsingEngine = (self.liveStreamTask != nil || self.status == .recording || self.status == .transcribing)
            let endingSessionID = self.activeSessionID
            self.sessionGeneration &+= 1
            self.activeSessionID = nil
            self.isArmed = false
            self.authToken = ""
            self.listener?.cancel()
            self.listener = nil
            self.listeningPort = 0
            self.armedUntilDate = nil
            self.remainingStandbySeconds = 0
            self.recordingElapsedSeconds = 0
            self.pendingStartID = nil
            self.activeDictationID = nil
            self.recordingStartDate = nil
            self.transcribingStartDate = nil
            self.status = .armed
            self.liveText = ""
            self.liveCommitted = ""
            self.livePartial = ""
            self.levels = Array(repeating: 0.08, count: 7)
            self.stopStandbyTimer()
            self.bumpRevision()

            _ = VokelSharedKeychain.updateSession { snap in
                snap.port = 0
                snap.token = ""
                snap.armedUntilEpoch = 0
            }

            // 2. Cut microphone hardware FIRST so a slow/stalled ASR call can never keep the mic open.
            let hadLiveActivity = self.liveActivityEnabledForSession
            self.liveActivityEnabledForSession = false
            self.recorder.cancelStandbyCapture()
            self.flushAndFinishChunkContinuation(trailing: [])
            await self.recorder.stopStandby()
            if hadLiveActivity {
                if let endingSessionID {
                    await KeyboardLiveActivityManager.shared.end(sessionID: endingSessionID)
                } else {
                    await KeyboardLiveActivityManager.shared.endAll()
                }
            }
            ControlCenter.shared.reloadControls(ofKind: "ca.gth.vokel.controls.keyboard")

            // 3. Cancel background stream task and shared ASR live session ONLY if keyboard actually owned it.
            let oldTask = self.liveStreamTask
            self.liveStreamTask = nil
            oldTask?.cancel()
            await oldTask?.value
            if wasUsingEngine {
                await self.engine.cancelLiveSession()
            }
        }
        disarmTask = task
        await task.value
    }

    private func refreshStandbyDeadline() {
        let deadline = Date().addingTimeInterval(TimeInterval(standbyDurationSeconds))
        armedUntilDate = deadline
        remainingStandbySeconds = standbyDurationSeconds
        _ = persistKeychainBridgeState()
        syncLiveActivity()
    }

    private func syncLiveActivity() {
        guard isArmed, !isDisarming, liveActivityEnabledForSession, let sessionID = activeSessionID else { return }
        let deadline = armedUntilDate ?? Date().addingTimeInterval(TimeInterval(standbyDurationSeconds))
        KeyboardLiveActivityManager.shared.scheduleUpdate(
            sessionID: sessionID,
            isRecording: status == .recording,
            armedUntil: deadline,
            languageCode: activeLanguage.rawValue,
            translationTargetCode: activeTranslationTarget.rawValue
        )
    }

    @discardableResult
    private func persistKeychainBridgeState() -> OSStatus {
        let port = listeningPort
        let token = authToken
        let armedUntil = armedUntilDate?.timeIntervalSince1970 ?? 0
        let theme = DictationController.shared.themeMode.rawValue
        return VokelSharedKeychain.updateSession { snap in
            snap.port = port
            snap.token = token
            snap.armedUntilEpoch = armedUntil
            snap.themeMode = theme
        }
    }

    private func startStandbyTimer() {
        stopStandbyTimer()
        standbyTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isArmed else { return }

                if self.status == .recording {
                    if let started = self.recordingStartDate {
                        self.recordingElapsedSeconds = max(0, Int(Date().timeIntervalSince(started)))
                    }
                    // Renew armedUntilEpoch periodically during active recording so reconnects still see the session alive.
                    if let deadline = self.armedUntilDate, deadline.timeIntervalSinceNow < 120 {
                        self.refreshStandbyDeadline()
                    }
                    // Server-side safety: auto-stop if keyboard disappeared/was killed (>10 s without authenticated contact)
                    // or reached the 5-minute single-utterance cap.
                    let silenceFromClient = Date().timeIntervalSince(self.lastClientContactDate)
                    if silenceFromClient >= self.clientHeartbeatTimeoutSeconds {
                        _ = await self.handleStopRequest(requestedReason: .clientLost, expectedDictationID: nil)
                        return
                    }
                    if self.recordingElapsedSeconds >= self.maxRecordingDurationSeconds {
                        _ = await self.handleStopRequest(requestedReason: .maxDuration, expectedDictationID: nil)
                        return
                    }
                    return
                }

                if self.status == .transcribing {
                    // Server-side hard deadline so a stalled ASR/refinement/translation call can never keep the mic alive forever.
                    if let started = self.transcribingStartDate,
                       Date().timeIntervalSince(started) >= self.transcribingTimeoutSeconds {
                        await self.recoverFromTranscribingTimeout()
                    }
                    return
                }

                guard let deadline = self.armedUntilDate else { return }
                let rem = Int(deadline.timeIntervalSinceNow.rounded(.down))
                if rem <= 0 {
                    await self.disarmSession()
                } else {
                    self.remainingStandbySeconds = rem
                }
            }
        }
    }

    private func recoverFromTranscribingTimeout() async {
        let salvaged = KeyboardTextFormatter.inline(liveText)
        let timedOutID = activeDictationID
        sessionGeneration &+= 1
        recorder.cancelStandbyCapture()
        flushAndFinishChunkContinuation(trailing: [])
        liveStreamTask?.cancel()
        liveStreamTask = nil

        // Preserve any partial live transcript before clearing state so long utterances are never silently lost.
        if !salvaged.isEmpty {
            syncSharedSessionMetadata(lastText: salvaged)
            finalText = salvaged
            finalDictationID = timedOutID
            finalTextUpdatedAt = Date().timeIntervalSince1970
            finalSequence &+= 1
        }

        pendingStartID = nil
        activeDictationID = nil
        recordingStartDate = nil
        transcribingStartDate = nil
        liveText = ""
        liveCommitted = ""
        livePartial = ""
        recordingElapsedSeconds = 0
        levels = Array(repeating: 0.08, count: 7)
        lastErrorMessage = L10n.tr("keyboard.error.timeout")
        status = .armed
        bumpRevision()
        if Date().timeIntervalSince(lastClientContactDate) >= clientHeartbeatTimeoutSeconds {
            await disarmSession()
        } else {
            refreshStandbyDeadline()
        }
    }

    private func stopStandbyTimer() {
        standbyTimer?.invalidate()
        standbyTimer = nil
    }

    // MARK: - Loopback NWListener (127.0.0.1 only)

    private final class OnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var consumed = false
        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if consumed { return false }
            consumed = true
            return true
        }
    }

    private func startLoopbackListener() async throws {
        listener?.cancel()
        listener = nil

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)

        let newListener = try NWListener(using: params)
        let newToken = KeyboardBridgeAuth.generateToken()

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()
            newListener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let port = newListener.port?.rawValue, port > 0, once.claim() {
                        continuation.resume(returning: port)
                    }
                case .failed(let err):
                    if once.claim() {
                        continuation.resume(throwing: err)
                    } else {
                        Task { @MainActor [weak self] in
                            guard let self, self.listener === newListener else { return }
                            self.listener = nil
                            self.listeningPort = 0
                        }
                    }
                case .cancelled:
                    if once.claim() {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        Task { @MainActor [weak self] in
                            guard let self, self.listener === newListener else { return }
                            self.listener = nil
                            self.listeningPort = 0
                        }
                    }
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] connection in
                self?.handleIncomingConnection(connection)
            }
            newListener.start(queue: listenerQueue)
        }

        self.listener = newListener
        self.listeningPort = boundPort
        self.authToken = newToken
    }

    private nonisolated func handleIncomingConnection(_ connection: NWConnection) {
        guard connectionLimiter.tryAcquire() else {
            connection.cancel()
            return
        }

        let closed = OnceFlag()
        let limiter = connectionLimiter
        let releaseSlot: @Sendable () -> Void = {
            guard closed.claim() else { return }
            limiter.release()
        }

        // Hard 5-second read timeout for incomplete/stalled local connections
        let timeout = ConnectionTimeout(after: 5.0, on: listenerQueue) {
            connection.cancel()
            releaseSlot()
        }

        connection.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled:
                timeout.cancel()
                releaseSlot()
            default:
                break
            }
        }
        connection.start(queue: listenerQueue)
        receiveHTTPRequest(on: connection, buffer: Data(), timeout: timeout, releaseSlot: releaseSlot)
    }

    private nonisolated func receiveHTTPRequest(
        on connection: NWConnection,
        buffer: Data,
        timeout: ConnectionTimeout,
        releaseSlot: @escaping @Sendable () -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] chunk, _, isComplete, error in
            guard let self else {
                timeout.cancel()
                connection.cancel()
                releaseSlot()
                return
            }
            var nextBuffer = buffer
            if let chunk, !chunk.isEmpty {
                nextBuffer.append(chunk)
            }
            if nextBuffer.count > 262_144 {
                timeout.cancel()
                self.sendHTTPResponse(connection: connection, statusCode: 413, body: Data("{\"error\":\"Payload too large\"}".utf8), releaseSlot: releaseSlot)
                return
            }

            switch Self.parseHTTPRequest(nextBuffer) {
            case .invalid:
                timeout.cancel()
                self.sendHTTPResponse(connection: connection, statusCode: 400, body: Data("{\"error\":\"Bad request\"}".utf8), releaseSlot: releaseSlot)
                return
            case .complete(let parsed):
                timeout.cancel()
                Task { @MainActor [weak self] in
                    guard let self else {
                        connection.cancel()
                        releaseSlot()
                        return
                    }
                    let (code, body) = await self.routeRequest(parsed)
                    self.sendHTTPResponse(connection: connection, statusCode: code, body: body, releaseSlot: releaseSlot)
                }
                return
            case .incomplete:
                if isComplete || error != nil {
                    timeout.cancel()
                    connection.cancel()
                    releaseSlot()
                    return
                }
                self.receiveHTTPRequest(on: connection, buffer: nextBuffer, timeout: timeout, releaseSlot: releaseSlot)
            }
        }
    }

    private struct ParsedHTTPRequest: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private enum HTTPParseOutcome: Sendable {
        case incomplete
        case invalid
        case complete(ParsedHTTPRequest)
    }

    /// Strict HTTP/1.1 framing validator (rejects negative, malformed, or oversized Content-Length before auth).
    private nonisolated static func parseHTTPRequest(_ data: Data) -> HTTPParseOutcome {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerRange = data.range(of: separator) else {
            return data.count > 16_384 ? .invalid : .incomplete
        }
        guard let headerText = String(data: data[..<headerRange.lowerBound], encoding: .utf8) else {
            return .invalid
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return .invalid }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return .invalid }
        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1])
        let path = rawPath.split(separator: "?").first.map(String.init) ?? rawPath

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return .invalid }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        let contentLength: Int
        if let rawLen = headers["content-length"] {
            guard let parsedLen = Int(rawLen), parsedLen >= 0, parsedLen <= 262_144 else {
                return .invalid
            }
            contentLength = parsedLen
        } else {
            contentLength = 0
        }

        let bodyStart = headerRange.upperBound
        let availableBody = data.count - bodyStart
        guard availableBody >= contentLength else { return .incomplete }
        let body = contentLength == 0 ? Data() : data.subdata(in: bodyStart..<(bodyStart + contentLength))
        return .complete(ParsedHTTPRequest(method: method, path: path, headers: headers, body: body))
    }

    private nonisolated func sendHTTPResponse(
        connection: NWConnection,
        statusCode: Int,
        body: Data,
        releaseSlot: @escaping @Sendable () -> Void
    ) {
        let reason: String
        switch statusCode {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 404: reason = "Not Found"
        case 409: reason = "Conflict"
        case 413: reason = "Payload Too Large"
        default: reason = "Error"
        }
        let header = "HTTP/1.1 \(statusCode) \(reason)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
            releaseSlot()
        })
    }

    // MARK: - Route Handling

    private func routeRequest(_ req: ParsedHTTPRequest) async -> (Int, Data) {
        guard isArmed, !isDisarming,
              KeyboardBridgeAuth.matches(expected: authToken, provided: req.headers["x-vokel-token"]) else {
            return (401, Data("{\"error\":\"Unauthorized\"}".utf8))
        }

        // Only refresh recording heartbeat from the owning dictation client (or when idle).
        let headerDictationID = req.headers["x-vokel-dictation-id"]
        if status != .recording {
            lastClientContactDate = Date()
        } else if let ownerID = activeDictationID, headerDictationID == ownerID {
            lastClientContactDate = Date()
        }

        switch (req.method, req.path) {
        case ("GET", "/state"):
            return (200, encodedState())

        case ("POST", "/start"):
            guard !isArming, !isDisarming else {
                return (409, encodedState())
            }
            let payload = try? JSONDecoder().decode(KeyboardStartRequest.self, from: req.body)
            let ok = await handleStartRequest(payload)
            return (ok ? 200 : 409, encodedState())

        case ("POST", "/stop"):
            let cmd = try? JSONDecoder().decode(KeyboardDictationCommandRequest.self, from: req.body)
            let requestedID = cmd?.dictationID ?? headerDictationID
            if let ownerID = activeDictationID ?? pendingStartID {
                guard let requestedID, !requestedID.isEmpty, requestedID == ownerID else {
                    return (409, encodedState())
                }
            }
            lastClientContactDate = Date()
            _ = await handleStopRequest(requestedReason: .userStop, expectedDictationID: requestedID)
            return (200, encodedState())

        case ("POST", "/cancel"):
            let cmd = try? JSONDecoder().decode(KeyboardDictationCommandRequest.self, from: req.body)
            let requestedID = cmd?.dictationID ?? headerDictationID
            if let ownerID = activeDictationID ?? pendingStartID {
                guard let requestedID, !requestedID.isEmpty, requestedID == ownerID else {
                    return (409, encodedState())
                }
            }
            if let requestedID, !requestedID.isEmpty {
                recordCancelledDictationID(requestedID)
            }
            lastClientContactDate = Date()
            await handleCancelRequest(expectedDictationID: requestedID)
            return (200, encodedState())

        case ("POST", "/config"):
            guard status == .armed, pendingStartID == nil, !isArming, !isDisarming else {
                return (409, encodedState())
            }
            if let cfg = try? JSONDecoder().decode(KeyboardConfigRequest.self, from: req.body) {
                applyConfig(cfg)
            }
            return (200, encodedState())

        case ("POST", "/disarm"):
            let response = encodedState()
            Task { @MainActor [weak self] in
                await self?.disarmSession()
            }
            return (200, response)

        default:
            return (404, Data("{\"error\":\"Not Found\"}".utf8))
        }
    }

    private func recordCancelledDictationID(_ id: String) {
        let now = Date()
        cancelledDictationIDs = cancelledDictationIDs.filter { now.timeIntervalSince($0.value) <= 30.0 }
        cancelledDictationIDs[id] = now
    }

    private func wasRecentlyCancelled(_ id: String) -> Bool {
        guard let ts = cancelledDictationIDs[id] else { return false }
        if Date().timeIntervalSince(ts) > 30.0 {
            cancelledDictationIDs.removeValue(forKey: id)
            return false
        }
        return true
    }

    private func currentBridgeState() -> KeyboardBridgeState {
        // Actively expire finalText once past the 15-minute retention window.
        if finalText != nil,
           finalTextUpdatedAt > 0,
           (Date().timeIntervalSince1970 - finalTextUpdatedAt) > KeyboardSharedSession.lastTextTTLSeconds {
            finalText = nil
            finalDictationID = nil
            finalTextUpdatedAt = 0
            clearedLastTextRevision &+= 1
            VokelSharedKeychain.purgeExpiredLastTextIfNeeded()
        }

        return KeyboardBridgeState(
            stateRevision: stateRevision,
            dictationID: activeDictationID,
            status: status,
            committedText: KeyboardTextFormatter.inline(liveCommitted),
            partialText: KeyboardTextFormatter.inline(livePartial),
            liveText: KeyboardTextFormatter.inline(liveText),
            finalText: finalText,
            finalDictationID: finalDictationID,
            finalTextUpdatedAt: finalTextUpdatedAt,
            finalSequence: finalSequence,
            clearedLastTextRevision: clearedLastTextRevision,
            levels: levels,
            detectedLanguage: detectedLanguage,
            languageCode: activeLanguage.rawValue,
            translationTargetCode: activeTranslationTarget.rawValue,
            recordingElapsedSeconds: recordingElapsedSeconds,
            remainingStandbySeconds: remainingStandbySeconds,
            noticeMessage: lastNoticeMessage,
            errorMessage: lastErrorMessage
        )
    }

    private func encodedState() -> Data {
        (try? JSONEncoder().encode(currentBridgeState())) ?? Data("{}".utf8)
    }

    private func applyConfig(_ cfg: KeyboardConfigRequest) {
        if let rawLang = cfg.languageCode, let parsed = DictationLanguage(rawValue: rawLang) {
            activeLanguage = parsed
        }
        let requestedTarget = cfg.translationTargetCode ?? activeTranslationTarget.rawValue
        let normalizedTarget = KeyboardTextFormatter.normalizedTranslationTarget(
            sourceCode: activeLanguage.rawValue,
            targetCode: requestedTarget
        )
        activeTranslationTarget = TranslationTarget(rawValue: normalizedTarget) ?? .off

        _ = VokelSharedKeychain.savePreferences(KeyboardSharedPreferences(
            languageCode: activeLanguage.rawValue,
            translationTargetCode: activeTranslationTarget.rawValue,
            updatedAt: Date().timeIntervalSince1970
        ))
        bumpRevision()
        refreshStandbyDeadline()
    }

    private enum StopReason {
        case userStop
        case interruption
        case captureFailure
        case clientLost
        case maxDuration
    }

    private func handleStartRequest(_ payload: KeyboardStartRequest?) async -> Bool {
        guard isArmed, !isArming, !isDisarming else { return false }
        guard !MeetingController.shared.isBusyStartingOrActive else {
            lastErrorMessage = L10n.tr("keyboard.error.meeting_active")
            bumpRevision()
            return false
        }
        guard !DictationController.shared.isTranscribingImportedAudio && !MeetingController.shared.isRetranscribingAudio else {
            lastErrorMessage = L10n.tr("diarization.error.asr_busy")
            bumpRevision()
            return false
        }
        // Reject concurrent /start whenever a dictation is already starting, recording, or transcribing.
        guard status == .armed, pendingStartID == nil else {
            return false
        }

        let gen = sessionGeneration
        let startID = (payload?.dictationID?.isEmpty == false ? payload?.dictationID : nil) ?? UUID().uuidString
        // Reject a delayed /start if the client already sent /cancel for this exact dictationID.
        guard !wasRecentlyCancelled(startID) else { return false }
        let dictation = DictationController.shared

        if let rawLang = payload?.languageCode, let parsed = DictationLanguage(rawValue: rawLang) {
            activeLanguage = parsed
        }
        let requestedTarget = payload?.translationTargetCode ?? activeTranslationTarget.rawValue
        let normalizedTarget = KeyboardTextFormatter.normalizedTranslationTarget(
            sourceCode: activeLanguage.rawValue,
            targetCode: requestedTarget
        )
        activeTranslationTarget = TranslationTarget(rawValue: normalizedTarget) ?? .off

        // Snapshot frozen language & target for this utterance BEFORE any suspension point.
        let frozenLanguage = activeLanguage
        let frozenTarget = activeTranslationTarget
        pendingStartID = startID
        activeDictationID = startID
        lastClientContactDate = Date()
        bumpRevision()

        if !recorder.isStandbyActive {
            do {
                try await recorder.startStandby(preferBuiltInMic: dictation.preferBuiltInMic)
            } catch {
                if pendingStartID == startID {
                    pendingStartID = nil
                    activeDictationID = nil
                }
                lastErrorMessage = error.localizedDescription
                bumpRevision()
                return false
            }
        }
        // Verify reservation survived any concurrent /cancel or disarmSession during startStandby().
        guard gen == sessionGeneration, isArmed, !isDisarming, pendingStartID == startID, status == .armed else {
            if pendingStartID == startID {
                pendingStartID = nil
                activeDictationID = nil
            }
            return false
        }

        pendingStartID = nil
        activeDictationID = startID
        activeRecordingLanguage = frozenLanguage
        activeRecordingTarget = frozenTarget
        lastErrorMessage = nil
        lastNoticeMessage = nil
        liveCommitted = ""
        livePartial = ""
        liveText = ""
        recordingElapsedSeconds = 0
        detectedLanguage = frozenLanguage == .auto ? nil : frozenLanguage.rawValue
        levels = Array(repeating: 0.12, count: 7)
        recordingStartDate = Date()
        transcribingStartDate = nil
        lastClientContactDate = Date()
        status = .recording
        bumpRevision()
        refreshStandbyDeadline()

        let fallbackCode = fallbackLanguageCode(for: frozenLanguage)
        let hints = dictation.vocabulary.hints(for: fallbackCode)

        let captureGen = recorder.beginStandbyCapture()
        let (stream, cont) = AsyncStream.makeStream(of: [Float].self, bufferingPolicy: .bufferingNewest(400))
        setActiveChunkContinuation(cont, generation: captureGen)
        let engineRef = engine

        cues.play(.start, soundEnabled: dictation.soundsEnabled, hapticsEnabled: dictation.hapticsEnabled)

        liveStreamTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let locked = try await engineRef.startLiveSession(
                    language: frozenLanguage,
                    autoFallbackCode: fallbackCode,
                    contextText: nil,
                    vocabulary: hints
                )
                await MainActor.run { [weak self] in
                    guard let self, self.sessionGeneration == gen else { return }
                    if let locked { self.detectedLanguage = locked }
                }
                for await chunk in stream {
                    if Task.isCancelled { break }
                    if let update = try await engineRef.pushLiveAudio(chunk) {
                        await MainActor.run { [weak self] in
                            guard let self, self.sessionGeneration == gen, self.status == .recording else { return }
                            self.detectedLanguage = update.resolvedLanguage
                            self.liveCommitted = update.committedText
                            self.livePartial = update.partialText
                            self.liveText = update.combinedText
                            self.bumpRevision()
                        }
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.sessionGeneration == gen else { return }
                    self.lastErrorMessage = error.localizedDescription
                    self.bumpRevision()
                }
            }
        }

        return true
    }

    private func handleStopRequest(requestedReason: StopReason, expectedDictationID: String?) async -> String? {
        // If /stop arrives while /start is still awaiting startStandby(), cancel the pending reservation cleanly.
        if let pending = pendingStartID, status == .armed {
            if expectedDictationID == nil || expectedDictationID == pending {
                pendingStartID = nil
                activeDictationID = nil
                bumpRevision()
            }
            return nil
        }

        guard status == .recording else { return finalText }
        if let expectedDictationID, !expectedDictationID.isEmpty, activeDictationID != expectedDictationID {
            return nil
        }

        let gen = sessionGeneration
        let finishingDictationID = activeDictationID
        let utteranceLanguage = activeRecordingLanguage
        let utteranceTarget = activeRecordingTarget
        let preservedFailure = (requestedReason == .captureFailure) ? lastErrorMessage : nil

        status = .transcribing
        transcribingStartDate = Date()
        bumpRevision()
        syncLiveActivity()

        let audioSeconds = recordingStartDate.map { Date().timeIntervalSince($0) } ?? 0
        recordingStartDate = nil

        let dictation = DictationController.shared
        if requestedReason == .userStop {
            cues.play(.stop, soundEnabled: dictation.soundsEnabled, hapticsEnabled: dictation.hapticsEnabled)
        }

        // Synchronously drain residual <160 ms chunk into AsyncStream BEFORE closing the stream.
        let (capturedSamples, trailingChunk) = recorder.endStandbyCapture()
        flushAndFinishChunkContinuation(trailing: trailingChunk)
        let finishingTask = liveStreamTask
        await finishingTask?.value
        if gen == sessionGeneration {
            liveStreamTask = nil
        }

        guard gen == sessionGeneration, isArmed, !isDisarming else {
            return nil
        }

        let started = CFAbsoluteTimeGetCurrent()
        let fallbackCode = fallbackLanguageCode(for: utteranceLanguage)
        let hints = dictation.vocabulary.hints(for: fallbackCode)

        var rawText = ""
        var resolvedCode = detectedLanguage ?? fallbackCode
        do {
            let result = try await engine.finishLiveSession(
                allCapturedSamples: capturedSamples,
                language: utteranceLanguage,
                autoFallbackCode: fallbackCode,
                contextText: nil,
                vocabulary: hints
            )
            rawText = KeyboardTextFormatter.inline(result.text)
            resolvedCode = result.resolvedLanguage
        } catch {
            rawText = KeyboardTextFormatter.inline(liveText)
            lastErrorMessage = preservedFailure ?? error.localizedDescription
        }

        guard gen == sessionGeneration, isArmed, !isDisarming else { return nil }

        guard !rawText.isEmpty else {
            liveText = ""
            liveCommitted = ""
            livePartial = ""
            recordingElapsedSeconds = 0
            levels = Array(repeating: 0.08, count: 7)
            activeDictationID = nil
            transcribingStartDate = nil
            if let preservedFailure {
                lastErrorMessage = preservedFailure
            } else {
                lastNoticeMessage = L10n.tr("keyboard.notice.no_speech")
            }
            status = .armed
            bumpRevision()
            refreshStandbyDeadline()
            return nil
        }

        // Optional on-device homophone refinement
        var refinedText = rawText
        if dictation.contextualRefinementEnabled {
            let refineHints = dictation.vocabulary.hints(for: resolvedCode, context: rawText)
            let outcome = await dictation.contextualRefiner.refine(
                text: rawText,
                languageCode: resolvedCode,
                vocabulary: refineHints
            )
            guard gen == sessionGeneration, isArmed, !isDisarming else { return nil }
            if outcome.didChange {
                refinedText = KeyboardTextFormatter.inline(outcome.text)
            }
        }

        // Optional offline translation (type directly in target language inside any app!)
        var translatedOut: String? = nil
        var usedTargetCode: String? = nil
        var notice: String? = nil
        if let targetCode = utteranceTarget.languageCode,
           targetCode.lowercased() != resolvedCode.lowercased() {
            let availability = await dictation.translator.availability(from: resolvedCode, to: targetCode)
            guard gen == sessionGeneration, isArmed, !isDisarming else { return nil }
            if availability == .installed {
                if let translated = try? await dictation.translator.translate(refinedText, from: resolvedCode, to: targetCode) {
                    let cleanTranslated = KeyboardTextFormatter.inline(translated)
                    if !cleanTranslated.isEmpty {
                        translatedOut = cleanTranslated
                        usedTargetCode = targetCode
                    } else {
                        notice = L10n.tr("keyboard.notice.translation_unavailable")
                    }
                } else {
                    notice = L10n.tr("keyboard.notice.translation_unavailable")
                }
            } else {
                notice = L10n.tr("keyboard.notice.translation_unavailable")
            }
        }

        guard gen == sessionGeneration, isArmed, !isDisarming else { return nil }

        let outputText = translatedOut ?? refinedText
        let procTime = CFAbsoluteTimeGetCurrent() - started
        let record = DictationRecord(
            text: refinedText,
            languageCode: resolvedCode,
            engineUsed: SpeechEngineChoice.tinyASR.rawValue,
            audioDurationSeconds: max(audioSeconds, Double(capturedSamples.count) / 16_000.0),
            processingSeconds: procTime,
            translatedText: translatedOut,
            targetLanguageCode: usedTargetCode
        )
        dictation.history.append(record)
        syncSharedSessionMetadata(lastText: outputText)

        finalText = outputText
        finalDictationID = finishingDictationID
        finalTextUpdatedAt = Date().timeIntervalSince1970
        finalSequence &+= 1
        lastNoticeMessage = notice
        if let preservedFailure {
            lastErrorMessage = preservedFailure
        }
        liveText = ""
        liveCommitted = ""
        livePartial = ""
        recordingElapsedSeconds = 0
        levels = Array(repeating: 0.08, count: 7)
        activeDictationID = nil
        transcribingStartDate = nil
        status = .armed
        bumpRevision()
        refreshStandbyDeadline()

        if requestedReason == .userStop {
            cues.notifySuccess(hapticsEnabled: dictation.hapticsEnabled)
        }
        return outputText
    }

    private func handleCancelRequest(expectedDictationID: String?) async {
        // Cancel an in-flight /start reservation before it transitions to .recording.
        if let pending = pendingStartID {
            if expectedDictationID == nil || expectedDictationID == pending {
                pendingStartID = nil
                activeDictationID = nil
                bumpRevision()
                refreshStandbyDeadline()
            }
            return
        }

        guard status == .recording else { return }
        if let expectedDictationID, !expectedDictationID.isEmpty, activeDictationID != expectedDictationID {
            return
        }

        let gen = sessionGeneration
        status = .transcribing // Prevent concurrent /start while cancelling live session
        transcribingStartDate = Date()
        bumpRevision()
        syncLiveActivity()

        recorder.cancelStandbyCapture()
        flushAndFinishChunkContinuation(trailing: [])
        let cancellingTask = liveStreamTask
        cancellingTask?.cancel()
        await cancellingTask?.value
        if gen == sessionGeneration {
            liveStreamTask = nil
            await engine.cancelLiveSession()
        }

        guard gen == sessionGeneration, isArmed, !isDisarming else { return }

        liveText = ""
        liveCommitted = ""
        livePartial = ""
        recordingElapsedSeconds = 0
        levels = Array(repeating: 0.08, count: 7)
        activeDictationID = nil
        recordingStartDate = nil
        transcribingStartDate = nil
        status = .armed
        bumpRevision()
        refreshStandbyDeadline()
        cues.play(.cancel, soundEnabled: DictationController.shared.soundsEnabled, hapticsEnabled: DictationController.shared.hapticsEnabled)
    }

    private func fallbackLanguageCode(for lang: DictationLanguage) -> String {
        if lang != .auto { return lang.rawValue }
        let preferred = Locale.preferredLanguages.first?.prefix(2).lowercased() ?? "fr"
        return preferred == "en" ? "en" : "fr"
    }
}
