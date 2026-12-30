import Foundation
import Observation

enum KeyboardConnectionState: Equatable {
    case checking
    case needsFullAccess
    case cold
    case armed
    case starting
    case recording
    case transcribing
}

/// Lightweight loopback client (`127.0.0.1`) inside `VokelKeyboard` communicating with `KeyboardSessionServer`.
/// Guards against out-of-order HTTP responses via monotonic `stateRevision` + local `commandGeneration`,
/// sends owning `dictationID` on commands & recording heartbeats, enforces the 15-min retention TTL dynamically,
/// requires 3 consecutive network failures before dropping to `.cold`, and avoids Keychain reads on every poll.
@MainActor
@Observable
final class KeyboardBridgeClient {
    private(set) var connectionState: KeyboardConnectionState = .checking
    private(set) var committedText: String = ""
    private(set) var partialText: String = ""
    private(set) var liveText: String = ""
    private(set) var levels: [Float] = Array(repeating: 0.08, count: 7)
    private(set) var languageCode: String = "auto"
    private(set) var translationTargetCode: String = "off"
    private(set) var detectedLanguage: String?
    private(set) var recordingElapsedSeconds: Int = 0
    private(set) var remainingStandbySeconds: Int = 0
    private(set) var lastSavedText: String = ""
    private(set) var lastSavedTextUpdatedAt: Double = 0
    private(set) var themeMode: String = "dark"
    private(set) var noticeMessage: String?
    private(set) var errorMessage: String?

    /// Returns the most recent dictation only while it remains within the 15-minute retention window.
    var validLastSavedText: String {
        guard !lastSavedText.isEmpty, lastSavedTextUpdatedAt > 0 else { return "" }
        guard (Date().timeIntervalSince1970 - lastSavedTextUpdatedAt) <= KeyboardSharedSession.lastTextTTLSeconds else {
            return ""
        }
        return lastSavedText
    }

    /// Delivers `(rawFinalText, finalDictationID)` so the controller can verify document identity before inserting.
    var onDeliverFinalText: ((String, String?) -> Void)?

    private var cachedSession: KeyboardSharedSession = .empty
    private var lastAppliedStateRevision: UInt64 = 0
    private var lastDeliveredSequence: UInt64 = 0
    private var lastClearedLastTextRevision: UInt64 = 0
    private var commandGeneration: UInt64 = 0
    private var activeDictationID: String?
    private var consecutiveFailures = 0
    private var pollTask: Task<Void, Never>?
    private var hasFullAccess = true
    private var stopAfterStartRequested = false
    private var coldFastPollingUntil: Date?

    private enum RequestTimeoutProfile {
        case quick   // GET /state, POST /config, POST /disarm (1.2 s)
        case command // POST /start, POST /cancel (6.0 s: audio standby or task cancel may take > 1 s)
        case finish  // POST /stop (35.0 s: ASR finish + refinement + translation)
    }

    private let quickSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 1.2
        cfg.timeoutIntervalForResource = 1.8
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    private let commandSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 6.0
        cfg.timeoutIntervalForResource = 8.0
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    private let longSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 35.0
        cfg.timeoutIntervalForResource = 40.0
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    func startMonitoring(hasFullAccess: Bool) {
        self.hasFullAccess = hasFullAccess
        reloadFromKeychain()
        if !hasFullAccess {
            connectionState = .needsFullAccess
            stopMonitoring()
            return
        }

        consecutiveFailures = 0
        coldFastPollingUntil = Date().addingTimeInterval(12.0)
        if connectionState != .armed && connectionState != .recording && connectionState != .transcribing {
            connectionState = cachedSession.isLikelyArmed ? .checking : .cold
        }

        pollTask?.cancel()
        pollTask = Task { [weak self] in
            guard let self else { return }
            await self.probeServerOnce(initialSync: true)
            while !Task.isCancelled {
                let intervalMs: UInt64
                switch self.connectionState {
                case .recording: intervalMs = 150
                case .transcribing, .starting: intervalMs = 260
                case .armed: intervalMs = 1000
                case .checking: intervalMs = 500
                case .cold:
                    let fast = self.coldFastPollingUntil.map { Date() < $0 } ?? false
                    intervalMs = fast ? 500 : 1400
                case .needsFullAccess: intervalMs = 1400
                }
                try? await Task.sleep(for: .milliseconds(intervalMs))
                if Task.isCancelled { break }

                if !self.lastSavedText.isEmpty && self.validLastSavedText.isEmpty {
                    self.lastSavedText = ""
                    self.lastSavedTextUpdatedAt = 0
                }

                if self.connectionState == .cold {
                    self.reloadFromKeychain()
                    if self.cachedSession.isLikelyArmed {
                        await self.probeServerOnce(initialSync: false)
                    }
                } else if self.connectionState != .starting {
                    await self.probeServerOnce(initialSync: false)
                }
            }
        }
    }

    func stopMonitoring() {
        pollTask?.cancel()
        pollTask = nil
    }

    func reloadFromKeychain() {
        let session = VokelSharedKeychain.peekSessionReadOnly()
        if session.port != cachedSession.port || session.token != cachedSession.token {
            lastAppliedStateRevision = 0
        }
        cachedSession = session
        let fresh = session.freshLastText
        lastSavedText = fresh
        lastSavedTextUpdatedAt = fresh.isEmpty ? 0 : session.lastTextUpdatedAt
        if !session.themeMode.isEmpty {
            themeMode = session.themeMode
        }

        let prefs = VokelSharedKeychain.loadPreferences()
        if connectionState == .cold || connectionState == .checking || connectionState == .needsFullAccess {
            if prefs.updatedAt > 0, !prefs.languageCode.isEmpty {
                languageCode = prefs.languageCode
                translationTargetCode = KeyboardTextFormatter.normalizedTranslationTarget(
                    sourceCode: languageCode,
                    targetCode: prefs.translationTargetCode
                )
            }
        }
    }

    func probeServerOnce(initialSync: Bool) async {
        guard hasFullAccess else {
            connectionState = .needsFullAccess
            return
        }
        if cachedSession.port == 0 || cachedSession.token.isEmpty {
            reloadFromKeychain()
        }
        guard cachedSession.port > 0, !cachedSession.token.isEmpty else {
            connectionState = .cold
            return
        }

        let probeGen = commandGeneration
        let ownerHeader = (connectionState == .recording) ? activeDictationID : nil

        do {
            let (statusCode, state) = try await sendRequest(
                method: "GET",
                path: "/state",
                body: nil,
                dictationIDHeader: ownerHeader,
                timeout: .quick
            )
            // Discard stale poll responses if a local command (/start, /stop, /cancel, /disarm) ran while in flight.
            guard probeGen == commandGeneration, connectionState != .starting else { return }

            if statusCode == 401 {
                reloadFromKeychain()
                handleProbeFailure(forceCold: !cachedSession.isLikelyArmed)
                return
            }
            guard let state else {
                handleProbeFailure(forceCold: false)
                return
            }
            consecutiveFailures = 0
            applyState(state, deliverFinal: !initialSync, allowRevisionReset: initialSync)
            if initialSync {
                lastDeliveredSequence = state.finalSequence
            }
        } catch {
            guard probeGen == commandGeneration, connectionState != .starting else { return }
            handleProbeFailure(forceCold: initialSync)
        }
    }

    private func handleProbeFailure(forceCold: Bool) {
        consecutiveFailures += 1
        if forceCold || consecutiveFailures >= 3 {
            connectionState = .cold
            activeDictationID = nil
            stopAfterStartRequested = false
            committedText = ""
            partialText = ""
            liveText = ""
            recordingElapsedSeconds = 0
            levels = Array(repeating: 0.08, count: 7)
            reloadFromKeychain()
        }
    }

    func startDictation(dictationID: String) async -> Bool {
        guard hasFullAccess else {
            connectionState = .needsFullAccess
            return false
        }
        if cachedSession.port == 0 || cachedSession.token.isEmpty {
            reloadFromKeychain()
        }
        guard cachedSession.port > 0, !cachedSession.token.isEmpty else {
            connectionState = .cold
            return false
        }
        guard connectionState == .armed else { return false }

        commandGeneration &+= 1
        let startGen = commandGeneration
        connectionState = .starting
        activeDictationID = dictationID
        stopAfterStartRequested = false
        errorMessage = nil
        noticeMessage = nil
        committedText = ""
        partialText = ""
        liveText = ""
        recordingElapsedSeconds = 0
        levels = Array(repeating: 0.14, count: 7)

        let normalizedTarget = KeyboardTextFormatter.normalizedTranslationTarget(
            sourceCode: languageCode,
            targetCode: translationTargetCode
        )
        translationTargetCode = normalizedTarget

        let payload = KeyboardStartRequest(
            dictationID: dictationID,
            languageCode: languageCode,
            translationTargetCode: normalizedTarget
        )

        do {
            let body = try JSONEncoder().encode(payload)
            let (statusCode, state) = try await sendRequest(
                method: "POST",
                path: "/start",
                body: body,
                dictationIDHeader: dictationID,
                timeout: .command
            )
            // If user cancelled or disarmed locally while /start was in flight, do not overwrite state.
            guard startGen == commandGeneration else { return false }

            if statusCode == 401 {
                activeDictationID = nil
                reloadFromKeychain()
                connectionState = .cold
                return false
            }
            if let state {
                consecutiveFailures = 0
                lastDeliveredSequence = state.finalSequence
                applyState(state, deliverFinal: false, allowRevisionReset: false)
                if statusCode == 409 {
                    activeDictationID = nil
                    if let msg = state.errorMessage, !msg.isEmpty {
                        errorMessage = msg
                    }
                    return false
                }
                if state.status == .recording {
                    activeDictationID = dictationID
                    if stopAfterStartRequested {
                        stopAfterStartRequested = false
                        await stopDictationAndInsert(dictationID: dictationID)
                    }
                }
                return state.status == .recording
            }
            activeDictationID = nil
            connectionState = .cold
            return false
        } catch {
            guard startGen == commandGeneration else { return false }
            let pendingStop = stopAfterStartRequested
            stopAfterStartRequested = false
            // Probe /state once before declaring `.cold` in case /start succeeded right at the timeout edge.
            connectionState = .checking
            await probeServerOnce(initialSync: false)
            if connectionState == .recording && activeDictationID == dictationID {
                if pendingStop {
                    await stopDictationAndInsert(dictationID: dictationID)
                }
                return true
            }
            activeDictationID = nil
            return false
        }
    }

    func stopDictationAndInsert(dictationID: String?) async {
        if connectionState == .starting {
            stopAfterStartRequested = true
            return
        }
        guard connectionState == .recording else { return }

        commandGeneration &+= 1
        let stopID = dictationID ?? activeDictationID
        connectionState = .transcribing
        do {
            let body = try? JSONEncoder().encode(KeyboardDictationCommandRequest(dictationID: stopID))
            let (_, state) = try await sendRequest(
                method: "POST",
                path: "/stop",
                body: body,
                dictationIDHeader: stopID,
                timeout: .finish
            )
            if let state {
                consecutiveFailures = 0
                applyState(state, deliverFinal: true, allowRevisionReset: false)
                reloadFromKeychain()
            } else {
                connectionState = .cold
            }
        } catch {
            errorMessage = error.localizedDescription
            await probeServerOnce(initialSync: false)
        }
    }

    func cancelDictation(dictationID: String?) async {
        stopAfterStartRequested = false
        guard connectionState == .recording || connectionState == .starting else { return }
        commandGeneration &+= 1
        let cancelID = dictationID ?? activeDictationID
        activeDictationID = nil
        committedText = ""
        partialText = ""
        liveText = ""
        recordingElapsedSeconds = 0
        levels = Array(repeating: 0.08, count: 7)
        do {
            let body = try? JSONEncoder().encode(KeyboardDictationCommandRequest(dictationID: cancelID))
            let (statusCode, state) = try await sendRequest(
                method: "POST",
                path: "/cancel",
                body: body,
                dictationIDHeader: cancelID,
                timeout: .command
            )
            if statusCode == 401 || state == nil {
                reloadFromKeychain()
                connectionState = .cold
            } else if let state {
                applyState(state, deliverFinal: false, allowRevisionReset: false)
            }
        } catch {
            connectionState = .checking
            await probeServerOnce(initialSync: false)
        }
    }

    /// Fire-and-forget cancel when the keyboard is dismissed mid-recording so the mic never stays hot.
    /// Only fires when THIS keyboard instance owns an active `dictationID`.
    func cancelDictationOnDisappear(dictationID: String?) {
        stopAfterStartRequested = false
        guard connectionState == .recording || connectionState == .starting,
              let cancelID = (dictationID?.isEmpty == false ? dictationID : activeDictationID),
              !cancelID.isEmpty,
              cachedSession.port > 0, !cachedSession.token.isEmpty,
              let url = URL(string: "http://127.0.0.1:\(cachedSession.port)/cancel") else { return }
        commandGeneration &+= 1
        activeDictationID = nil

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(cachedSession.token, forHTTPHeaderField: "X-Vokel-Token")
        req.setValue(cancelID, forHTTPHeaderField: "X-Vokel-Dictation-ID")
        req.httpBody = try? JSONEncoder().encode(KeyboardDictationCommandRequest(dictationID: cancelID))
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let session = commandSession
        Task.detached(priority: .utility) {
            _ = try? await session.data(for: req)
        }
    }

    func disarmStandby() async {
        commandGeneration &+= 1
        activeDictationID = nil
        stopAfterStartRequested = false
        guard cachedSession.port > 0, !cachedSession.token.isEmpty else {
            connectionState = .cold
            return
        }
        _ = try? await sendRequest(method: "POST", path: "/disarm", body: nil, dictationIDHeader: nil, timeout: .quick)
        connectionState = .cold
        committedText = ""
        partialText = ""
        liveText = ""
        recordingElapsedSeconds = 0
        remainingStandbySeconds = 0
        levels = Array(repeating: 0.08, count: 7)
    }

    func updateLanguage(_ code: String) async {
        languageCode = code
        translationTargetCode = KeyboardTextFormatter.normalizedTranslationTarget(
            sourceCode: code,
            targetCode: translationTargetCode
        )
        _ = VokelSharedKeychain.savePreferences(KeyboardSharedPreferences(
            languageCode: languageCode,
            translationTargetCode: translationTargetCode,
            updatedAt: Date().timeIntervalSince1970
        ))
        guard connectionState == .armed else { return }
        let reqGen = commandGeneration
        let req = KeyboardConfigRequest(languageCode: languageCode, translationTargetCode: translationTargetCode)
        if let body = try? JSONEncoder().encode(req),
           let (_, state) = try? await sendRequest(method: "POST", path: "/config", body: body, dictationIDHeader: nil, timeout: .quick),
           let state,
           reqGen == commandGeneration,
           connectionState != .starting {
            applyState(state, deliverFinal: false, allowRevisionReset: false)
        }
    }

    func updateTranslationTarget(_ code: String) async {
        translationTargetCode = KeyboardTextFormatter.normalizedTranslationTarget(
            sourceCode: languageCode,
            targetCode: code
        )
        _ = VokelSharedKeychain.savePreferences(KeyboardSharedPreferences(
            languageCode: languageCode,
            translationTargetCode: translationTargetCode,
            updatedAt: Date().timeIntervalSince1970
        ))
        guard connectionState == .armed else { return }
        let reqGen = commandGeneration
        let req = KeyboardConfigRequest(languageCode: nil, translationTargetCode: translationTargetCode)
        if let body = try? JSONEncoder().encode(req),
           let (_, state) = try? await sendRequest(method: "POST", path: "/config", body: body, dictationIDHeader: nil, timeout: .quick),
           let state,
           reqGen == commandGeneration,
           connectionState != .starting {
            applyState(state, deliverFinal: false, allowRevisionReset: false)
        }
    }

    func storeUninsertedFallbackText(_ text: String) {
        let cleaned = KeyboardTextFormatter.inline(text)
        if !cleaned.isEmpty {
            lastSavedText = cleaned
            lastSavedTextUpdatedAt = Date().timeIntervalSince1970
        }
    }

    private func applyState(_ state: KeyboardBridgeState, deliverFinal: Bool, allowRevisionReset: Bool) {
        if !allowRevisionReset && state.stateRevision < lastAppliedStateRevision {
            return
        }
        lastAppliedStateRevision = state.stateRevision

        switch state.status {
        case .armed:
            connectionState = .armed
            if state.dictationID == nil {
                activeDictationID = nil
            }
        case .recording:
            connectionState = .recording
        case .transcribing:
            connectionState = .transcribing
        }

        committedText = state.committedText
        partialText = state.partialText
        liveText = state.liveText
        if state.levels.count == 7 {
            levels = state.levels
        }
        detectedLanguage = state.detectedLanguage
        languageCode = state.languageCode
        translationTargetCode = KeyboardTextFormatter.normalizedTranslationTarget(
            sourceCode: state.languageCode,
            targetCode: state.translationTargetCode
        )
        recordingElapsedSeconds = state.recordingElapsedSeconds
        remainingStandbySeconds = state.remainingStandbySeconds
        noticeMessage = state.noticeMessage
        errorMessage = state.errorMessage

        // Mirror host history deletion or TTL expiration cleanly without Keychain polling on every tick.
        if state.clearedLastTextRevision > lastClearedLastTextRevision {
            lastClearedLastTextRevision = state.clearedLastTextRevision
            lastSavedText = ""
            lastSavedTextUpdatedAt = 0
        }

        if deliverFinal,
           state.finalSequence > lastDeliveredSequence,
           let finalText = state.finalText,
           !finalText.isEmpty {
            let updatedAt = state.finalTextUpdatedAt > 0 ? state.finalTextUpdatedAt : Date().timeIntervalSince1970
            let isFresh = (Date().timeIntervalSince1970 - updatedAt) <= KeyboardSharedSession.lastTextTTLSeconds
            lastDeliveredSequence = state.finalSequence
            if isFresh {
                lastSavedText = finalText
                lastSavedTextUpdatedAt = updatedAt
                onDeliverFinalText?(finalText, state.finalDictationID)
            }
        }
    }

    private func sendRequest(
        method: String,
        path: String,
        body: Data?,
        dictationIDHeader: String?,
        timeout: RequestTimeoutProfile
    ) async throws -> (Int, KeyboardBridgeState?) {
        guard let url = URL(string: "http://127.0.0.1:\(cachedSession.port)\(path)") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(cachedSession.token, forHTTPHeaderField: "X-Vokel-Token")
        if let dictationIDHeader, !dictationIDHeader.isEmpty {
            request.setValue(dictationIDHeader, forHTTPHeaderField: "X-Vokel-Dictation-ID")
        }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let session: URLSession
        switch timeout {
        case .quick: session = quickSession
        case .command: session = commandSession
        case .finish: session = longSession
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        let decoded = try? JSONDecoder().decode(KeyboardBridgeState.self, from: data)
        return (http.statusCode, decoded)
    }
}
