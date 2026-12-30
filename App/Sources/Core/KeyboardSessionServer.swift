import Foundation
import Network
import Observation
import UIKit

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

    // Observable state for Vokel's UI banner
    private(set) var isArmed = false
    private(set) var status: KeyboardBridgeStatus = .armed
    private(set) var remainingStandbySeconds: Int = 0
    private(set) var liveText: String = ""
    private(set) var lastErrorMessage: String?

    let standbyDurationSeconds: Int = 300 // 5 minutes idle timeout (resets after every dictation)

    private var listener: NWListener?
    private var listeningPort: UInt16 = 0
    private var authToken: String = ""
    private var armedUntilDate: Date?
    private var standbyTimer: Timer?

    // Active dictation state driven by VokelKeyboard
    private var levels: [Float] = Array(repeating: 0.08, count: 7)
    private var liveCommitted = ""
    private var livePartial = ""
    private var detectedLanguage: String?
    private var finalText: String?
    private var finalSequence: UInt64 = 0
    private var pendingBeforeCursor: String?
    private var activeLanguage: DictationLanguage = .auto
    private var activeTranslationTarget: TranslationTarget = .off
    private var audioChunkContinuation: AsyncStream<[Float]>.Continuation?
    private var liveStreamTask: Task<Void, Never>?
    private var recordingStartDate: Date?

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
        recorder.onSamplesChunk = { [weak self] chunk in
            Task { @MainActor [weak self] in
                self?.audioChunkContinuation?.yield(chunk)
            }
        }
        recorder.onInterruption = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.status == .recording {
                    _ = await self.handleStopRequest()
                }
            }
        }
        recorder.onInterruptionEnded = { [weak self] shouldResume in
            Task { @MainActor [weak self] in
                guard let self, self.isArmed, shouldResume else { return }
                try? await self.recorder.startStandby(preferBuiltInMic: DictationController.shared.preferBuiltInMic)
            }
        }
    }

    var currentPort: UInt16 { listeningPort }
    var currentAuthToken: String { authToken }

    /// Synchronizes current language, translation target, and latest transcript into Shared Keychain
    /// so `VokelKeyboard` always knows the latest state even before arming.
    func syncSharedMetadata(lastText: String? = nil) {
        let dictation = DictationController.shared
        let lang = dictation.selectedLanguage.rawValue
        let target = dictation.translationTarget.rawValue
        VokelSharedKeychain.update { snap in
            snap.languageCode = lang
            snap.translationTargetCode = target
            if let lastText, !lastText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                snap.lastText = lastText.trimmingCharacters(in: .whitespacesAndNewlines)
                snap.lastTextUpdatedAt = Date().timeIntervalSince1970
            }
        }
    }

    /// Arms the warm background audio session + 127.0.0.1 loopback server so VokelKeyboard
    /// can trigger zero-switch offline voice typing directly inside any app.
    @discardableResult
    func armSession(startAudioStandby: Bool = true) async -> Bool {
        let dictation = DictationController.shared
        guard !MeetingController.shared.isActive else {
            lastErrorMessage = L10n.tr("keyboard.error.meeting_active")
            return false
        }

        if dictation.phase == .recording || dictation.phase == .starting {
            await dictation.stopAndTranscribe()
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

        lastErrorMessage = nil
        activeLanguage = dictation.selectedLanguage
        activeTranslationTarget = dictation.translationTarget

        do {
            if listener == nil {
                try await startLoopbackListener()
            }
            if startAudioStandby {
                try await recorder.startStandby(preferBuiltInMic: dictation.preferBuiltInMic)
            }
        } catch {
            lastErrorMessage = error.localizedDescription
            await disarmSession()
            return false
        }

        // Prewarm selected TinyASR model pack in background so first keyboard tap is instantaneous.
        let langToWarm = activeLanguage
        Task.detached(priority: .utility) { [engine] in
            try? await engine.prewarm(language: langToWarm)
        }

        isArmed = true
        status = .armed
        liveText = ""
        liveCommitted = ""
        livePartial = ""
        levels = Array(repeating: 0.08, count: 7)
        refreshStandbyDeadline()
        startStandbyTimer()
        persistKeychainBridgeState()
        cues.notifySuccess(hapticsEnabled: dictation.hapticsEnabled)
        return true
    }

    func disarmSession() async {
        stopStandbyTimer()
        audioChunkContinuation?.finish()
        audioChunkContinuation = nil
        liveStreamTask?.cancel()
        await liveStreamTask?.value
        liveStreamTask = nil
        await engine.cancelLiveSession()
        await recorder.stopStandby()

        listener?.cancel()
        listener = nil
        listeningPort = 0
        authToken = ""
        armedUntilDate = nil
        remainingStandbySeconds = 0
        isArmed = false
        status = .armed
        liveText = ""
        liveCommitted = ""
        livePartial = ""
        levels = Array(repeating: 0.08, count: 7)

        VokelSharedKeychain.update { snap in
            snap.port = 0
            snap.token = ""
            snap.armedUntilEpoch = 0
        }
    }

    private func refreshStandbyDeadline() {
        let deadline = Date().addingTimeInterval(TimeInterval(standbyDurationSeconds))
        armedUntilDate = deadline
        remainingStandbySeconds = standbyDurationSeconds
        persistKeychainBridgeState()
    }

    private func persistKeychainBridgeState() {
        let port = listeningPort
        let token = authToken
        let armedUntil = armedUntilDate?.timeIntervalSince1970 ?? 0
        let lang = activeLanguage.rawValue
        let target = activeTranslationTarget.rawValue
        VokelSharedKeychain.update { snap in
            snap.port = port
            snap.token = token
            snap.armedUntilEpoch = armedUntil
            snap.languageCode = lang
            snap.translationTargetCode = target
        }
    }

    private func startStandbyTimer() {
        stopStandbyTimer()
        standbyTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isArmed else { return }
                if self.status == .recording || self.status == .transcribing {
                    self.remainingStandbySeconds = self.standbyDurationSeconds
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
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)

        let newListener = try NWListener(using: params)
        let newToken = KeyboardBridgeAuth.generateToken()

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()
            newListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let port = newListener.port?.rawValue, port > 0, once.claim() {
                        continuation.resume(returning: port)
                    }
                case .failed(let err):
                    if once.claim() {
                        continuation.resume(throwing: err)
                    }
                case .cancelled:
                    if once.claim() {
                        continuation.resume(throwing: CancellationError())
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
        connection.start(queue: listenerQueue)
        receiveHTTPRequest(on: connection, buffer: Data())
    }

    private nonisolated func receiveHTTPRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] chunk, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var nextBuffer = buffer
            if let chunk, !chunk.isEmpty {
                nextBuffer.append(chunk)
            }
            if nextBuffer.count > 262_144 {
                self.sendHTTPResponse(connection: connection, statusCode: 413, body: Data("{\"error\":\"Payload too large\"}".utf8))
                return
            }

            if let parsed = Self.parseHTTPRequestIfComplete(nextBuffer) {
                Task { @MainActor [weak self] in
                    guard let self else {
                        connection.cancel()
                        return
                    }
                    let (code, body) = await self.routeRequest(parsed)
                    self.sendHTTPResponse(connection: connection, statusCode: code, body: body)
                }
                return
            }

            if isComplete || error != nil {
                connection.cancel()
                return
            }
            self.receiveHTTPRequest(on: connection, buffer: nextBuffer)
        }
    }

    private struct ParsedHTTPRequest: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private nonisolated static func parseHTTPRequestIfComplete(_ data: Data) -> ParsedHTTPRequest? {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerRange = data.range(of: separator) else { return nil }
        guard let headerText = String(data: data[..<headerRange.lowerBound], encoding: .utf8) else { return nil }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1])
        let path = rawPath.split(separator: "?").first.map(String.init) ?? rawPath

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = headerRange.upperBound
        let availableBody = data.count - bodyStart
        guard availableBody >= contentLength else { return nil }
        let body = data.subdata(in: bodyStart..<(bodyStart + contentLength))
        return ParsedHTTPRequest(method: method, path: path, headers: headers, body: body)
    }

    private nonisolated func sendHTTPResponse(connection: NWConnection, statusCode: Int, body: Data) {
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
        })
    }

    // MARK: - Route Handling

    private func routeRequest(_ req: ParsedHTTPRequest) async -> (Int, Data) {
        guard KeyboardBridgeAuth.matches(expected: authToken, provided: req.headers["x-vokel-token"]) else {
            return (401, Data("{\"error\":\"Unauthorized\"}".utf8))
        }

        switch (req.method, req.path) {
        case ("GET", "/state"):
            return (200, encodedState())

        case ("POST", "/start"):
            let payload = try? JSONDecoder().decode(KeyboardStartRequest.self, from: req.body)
            let ok = await handleStartRequest(payload)
            return (ok ? 200 : 409, encodedState())

        case ("POST", "/stop"):
            _ = await handleStopRequest()
            return (200, encodedState())

        case ("POST", "/cancel"):
            await handleCancelRequest()
            return (200, encodedState())

        case ("POST", "/config"):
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

    private func currentBridgeState() -> KeyboardBridgeState {
        KeyboardBridgeState(
            status: status,
            liveText: liveText,
            finalText: finalText,
            finalSequence: finalSequence,
            levels: levels,
            detectedLanguage: detectedLanguage,
            languageCode: activeLanguage.rawValue,
            translationTargetCode: activeTranslationTarget.rawValue,
            remainingStandbySeconds: remainingStandbySeconds,
            errorMessage: lastErrorMessage
        )
    }

    private func encodedState() -> Data {
        (try? JSONEncoder().encode(currentBridgeState())) ?? Data("{}".utf8)
    }

    private func applyConfig(_ cfg: KeyboardConfigRequest) {
        let dictation = DictationController.shared
        if let rawLang = cfg.languageCode, let parsed = DictationLanguage(rawValue: rawLang) {
            activeLanguage = parsed
            dictation.selectedLanguage = parsed
        }
        if let rawTarget = cfg.translationTargetCode, let parsed = TranslationTarget(rawValue: rawTarget) {
            activeTranslationTarget = parsed
            dictation.translationTarget = parsed
        }
        refreshStandbyDeadline()
    }

    private func handleStartRequest(_ payload: KeyboardStartRequest?) async -> Bool {
        guard !MeetingController.shared.isActive else {
            lastErrorMessage = L10n.tr("keyboard.error.meeting_active")
            return false
        }
        guard status == .armed else { return status == .recording }

        let dictation = DictationController.shared
        if let rawLang = payload?.languageCode, let parsed = DictationLanguage(rawValue: rawLang) {
            activeLanguage = parsed
            dictation.selectedLanguage = parsed
        } else {
            activeLanguage = dictation.selectedLanguage
        }
        if let rawTarget = payload?.translationTargetCode, let parsed = TranslationTarget(rawValue: rawTarget) {
            activeTranslationTarget = parsed
            dictation.translationTarget = parsed
        } else {
            activeTranslationTarget = dictation.translationTarget
        }

        if !recorder.isStandbyActive {
            do {
                try await recorder.startStandby(preferBuiltInMic: dictation.preferBuiltInMic)
            } catch {
                lastErrorMessage = error.localizedDescription
                return false
            }
        }

        pendingBeforeCursor = payload?.beforeCursor
        lastErrorMessage = nil
        liveCommitted = ""
        livePartial = ""
        liveText = ""
        detectedLanguage = activeLanguage == .auto ? nil : activeLanguage.rawValue
        levels = Array(repeating: 0.12, count: 7)
        recordingStartDate = Date()
        status = .recording
        refreshStandbyDeadline()

        let fallbackCode = fallbackLanguageCode(for: activeLanguage)
        let hints = dictation.vocabulary.hints(for: fallbackCode)

        audioChunkContinuation?.finish()
        let (stream, cont) = AsyncStream.makeStream(of: [Float].self, bufferingPolicy: .bufferingNewest(400))
        audioChunkContinuation = cont
        let engineRef = engine
        let lang = activeLanguage

        recorder.beginStandbyCapture()
        cues.play(.start, soundEnabled: dictation.soundsEnabled, hapticsEnabled: dictation.hapticsEnabled)

        liveStreamTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let locked = try await engineRef.startLiveSession(
                    language: lang,
                    autoFallbackCode: fallbackCode,
                    contextText: nil,
                    vocabulary: hints
                )
                await MainActor.run { [weak self] in
                    if let locked { self?.detectedLanguage = locked }
                }
                for await chunk in stream {
                    if Task.isCancelled { break }
                    if let update = try await engineRef.pushLiveAudio(chunk) {
                        await MainActor.run { [weak self] in
                            guard let self, self.status == .recording else { return }
                            self.detectedLanguage = update.resolvedLanguage
                            self.liveCommitted = update.committedText
                            self.livePartial = update.partialText
                            self.liveText = update.combinedText
                        }
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.lastErrorMessage = error.localizedDescription
                }
            }
        }

        return true
    }

    private func handleStopRequest() async -> String? {
        guard status == .recording else { return finalText }
        status = .transcribing
        let audioSeconds = recordingStartDate.map { Date().timeIntervalSince($0) } ?? 0
        recordingStartDate = nil

        let dictation = DictationController.shared
        cues.play(.stop, soundEnabled: dictation.soundsEnabled, hapticsEnabled: dictation.hapticsEnabled)

        let capturedSamples = recorder.endStandbyCapture()
        audioChunkContinuation?.finish()
        audioChunkContinuation = nil
        await liveStreamTask?.value
        liveStreamTask = nil

        let started = CFAbsoluteTimeGetCurrent()
        let fallbackCode = fallbackLanguageCode(for: activeLanguage)
        let hints = dictation.vocabulary.hints(for: fallbackCode)

        var rawText = ""
        var resolvedCode = detectedLanguage ?? fallbackCode
        do {
            let result = try await engine.finishLiveSession(
                allCapturedSamples: capturedSamples,
                language: activeLanguage,
                autoFallbackCode: fallbackCode,
                contextText: nil,
                vocabulary: hints
            )
            rawText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            resolvedCode = result.resolvedLanguage
        } catch {
            rawText = liveText.trimmingCharacters(in: .whitespacesAndNewlines)
            lastErrorMessage = error.localizedDescription
        }

        guard !rawText.isEmpty else {
            liveText = ""
            liveCommitted = ""
            livePartial = ""
            levels = Array(repeating: 0.08, count: 7)
            status = .armed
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
            if outcome.didChange {
                refinedText = outcome.text
            }
        }

        // Optional offline translation (type directly in target language inside any app!)
        var translatedOut: String? = nil
        var usedTargetCode: String? = nil
        if let targetCode = activeTranslationTarget.languageCode,
           targetCode.lowercased() != resolvedCode.lowercased() {
            let availability = await dictation.translator.availability(from: resolvedCode, to: targetCode)
            if availability == .installed,
               let translated = try? await dictation.translator.translate(refinedText, from: resolvedCode, to: targetCode),
               !translated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                translatedOut = translated.trimmingCharacters(in: .whitespacesAndNewlines)
                usedTargetCode = targetCode
            }
        }

        let outputToInsertBase = translatedOut ?? refinedText
        let formattedForCursor = KeyboardTextFormatter.formatForInsertion(
            beforeCursor: pendingBeforeCursor,
            text: outputToInsertBase
        )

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

        syncSharedMetadata(lastText: outputToInsertBase)

        finalText = formattedForCursor
        finalSequence &+= 1
        liveText = formattedForCursor
        liveCommitted = ""
        livePartial = ""
        levels = Array(repeating: 0.08, count: 7)
        pendingBeforeCursor = nil
        status = .armed
        refreshStandbyDeadline()
        cues.notifySuccess(hapticsEnabled: dictation.hapticsEnabled)
        return formattedForCursor
    }

    private func handleCancelRequest() async {
        guard status == .recording else { return }
        _ = recorder.endStandbyCapture()
        audioChunkContinuation?.finish()
        audioChunkContinuation = nil
        liveStreamTask?.cancel()
        await liveStreamTask?.value
        liveStreamTask = nil
        await engine.cancelLiveSession()

        liveText = ""
        liveCommitted = ""
        livePartial = ""
        levels = Array(repeating: 0.08, count: 7)
        pendingBeforeCursor = nil
        recordingStartDate = nil
        status = .armed
        refreshStandbyDeadline()
        cues.play(.cancel, soundEnabled: DictationController.shared.soundsEnabled, hapticsEnabled: DictationController.shared.hapticsEnabled)
    }

    private func fallbackLanguageCode(for lang: DictationLanguage) -> String {
        if lang != .auto { return lang.rawValue }
        let preferred = Locale.preferredLanguages.first?.prefix(2).lowercased() ?? "fr"
        return preferred == "en" ? "en" : "fr"
    }
}
