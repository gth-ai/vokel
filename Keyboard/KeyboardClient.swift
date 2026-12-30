import Foundation
import Observation

enum KeyboardConnectionState: Equatable {
    case checking
    case needsFullAccess
    case cold
    case armed
    case recording
    case transcribing
}

/// Lightweight loopback client (`127.0.0.1`) inside `VokelKeyboard` communicating with the host `Vokel`
/// app's `KeyboardSessionServer` using the shared Keychain auth token.
@MainActor
@Observable
final class KeyboardBridgeClient {
    private(set) var connectionState: KeyboardConnectionState = .checking
    private(set) var liveText: String = ""
    private(set) var levels: [Float] = Array(repeating: 0.08, count: 7)
    private(set) var languageCode: String = "auto"
    private(set) var translationTargetCode: String = "off"
    private(set) var detectedLanguage: String?
    private(set) var remainingStandbySeconds: Int = 0
    private(set) var lastSavedText: String = ""
    private(set) var errorMessage: String?

    var onInsertText: ((String) -> Void)?

    private var snapshot: KeyboardSharedSnapshot = .empty
    private var lastDeliveredSequence: UInt64 = 0
    private var pollTask: Task<Void, Never>?
    private var hasFullAccess = true

    private let quickSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 0.8
        cfg.timeoutIntervalForResource = 1.2
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    private let longSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 25.0
        cfg.timeoutIntervalForResource = 30.0
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    func startMonitoring(hasFullAccess: Bool) {
        self.hasFullAccess = hasFullAccess
        refreshSnapshotFromKeychain()
        if !hasFullAccess {
            connectionState = .needsFullAccess
            stopMonitoring()
            return
        }

        pollTask?.cancel()
        pollTask = Task { [weak self] in
            guard let self else { return }
            await self.probeServerOnce(initialSync: true)
            while !Task.isCancelled {
                let intervalMs: UInt64 = (self.connectionState == .recording || self.connectionState == .transcribing) ? 140 : 1200
                try? await Task.sleep(for: .milliseconds(intervalMs))
                if Task.isCancelled { break }
                if self.connectionState == .cold {
                    self.refreshSnapshotFromKeychain()
                    if self.snapshot.isLikelyArmed {
                        await self.probeServerOnce(initialSync: false)
                    }
                } else if self.connectionState != .transcribing {
                    await self.probeServerOnce(initialSync: false)
                }
            }
        }
    }

    func stopMonitoring() {
        pollTask?.cancel()
        pollTask = nil
    }

    func refreshSnapshotFromKeychain() {
        let loaded = VokelSharedKeychain.load()
        snapshot = loaded
        if !loaded.languageCode.isEmpty {
            languageCode = loaded.languageCode
        }
        if !loaded.translationTargetCode.isEmpty {
            translationTargetCode = loaded.translationTargetCode
        }
        lastSavedText = loaded.lastText
    }

    func probeServerOnce(initialSync: Bool) async {
        guard hasFullAccess else {
            connectionState = .needsFullAccess
            return
        }
        refreshSnapshotFromKeychain()
        guard snapshot.port > 0, !snapshot.token.isEmpty else {
            connectionState = .cold
            return
        }
        do {
            let state = try await sendRequest(method: "GET", path: "/state", body: nil, useLongTimeout: false)
            applyState(state, deliverFinal: !initialSync)
            if initialSync {
                lastDeliveredSequence = state.finalSequence
            }
        } catch {
            if connectionState != .transcribing {
                connectionState = .cold
                liveText = ""
                levels = Array(repeating: 0.08, count: 7)
            }
        }
    }

    func startDictation(beforeCursor: String?) async -> Bool {
        guard hasFullAccess else {
            connectionState = .needsFullAccess
            return false
        }
        refreshSnapshotFromKeychain()
        guard snapshot.port > 0, !snapshot.token.isEmpty else {
            connectionState = .cold
            return false
        }
        errorMessage = nil
        liveText = ""
        levels = Array(repeating: 0.14, count: 7)
        let payload = KeyboardStartRequest(
            beforeCursor: beforeCursor,
            languageCode: languageCode,
            translationTargetCode: translationTargetCode
        )
        do {
            let body = try JSONEncoder().encode(payload)
            let state = try await sendRequest(method: "POST", path: "/start", body: body, useLongTimeout: false)
            lastDeliveredSequence = state.finalSequence
            applyState(state, deliverFinal: false)
            return state.status == .recording
        } catch {
            connectionState = .cold
            return false
        }
    }

    func stopDictationAndInsert() async {
        guard connectionState == .recording else { return }
        connectionState = .transcribing
        do {
            let state = try await sendRequest(method: "POST", path: "/stop", body: nil, useLongTimeout: true)
            applyState(state, deliverFinal: true)
            refreshSnapshotFromKeychain()
        } catch {
            errorMessage = error.localizedDescription
            connectionState = .cold
        }
    }

    func cancelDictation() async {
        guard connectionState == .recording else { return }
        liveText = ""
        levels = Array(repeating: 0.08, count: 7)
        do {
            let state = try await sendRequest(method: "POST", path: "/cancel", body: nil, useLongTimeout: false)
            applyState(state, deliverFinal: false)
        } catch {
            connectionState = .cold
        }
    }

    func disarmStandby() async {
        guard snapshot.port > 0, !snapshot.token.isEmpty else {
            connectionState = .cold
            return
        }
        _ = try? await sendRequest(method: "POST", path: "/disarm", body: nil, useLongTimeout: false)
        connectionState = .cold
        liveText = ""
        remainingStandbySeconds = 0
        levels = Array(repeating: 0.08, count: 7)
    }

    func updateLanguage(_ code: String) async {
        languageCode = code
        VokelSharedKeychain.update { $0.languageCode = code }
        guard connectionState == .armed else { return }
        let req = KeyboardConfigRequest(languageCode: code, translationTargetCode: nil)
        if let body = try? JSONEncoder().encode(req),
           let state = try? await sendRequest(method: "POST", path: "/config", body: body, useLongTimeout: false) {
            applyState(state, deliverFinal: false)
        }
    }

    func updateTranslationTarget(_ code: String) async {
        translationTargetCode = code
        VokelSharedKeychain.update { $0.translationTargetCode = code }
        guard connectionState == .armed else { return }
        let req = KeyboardConfigRequest(languageCode: nil, translationTargetCode: code)
        if let body = try? JSONEncoder().encode(req),
           let state = try? await sendRequest(method: "POST", path: "/config", body: body, useLongTimeout: false) {
            applyState(state, deliverFinal: false)
        }
    }

    private func applyState(_ state: KeyboardBridgeState, deliverFinal: Bool) {
        switch state.status {
        case .armed: connectionState = .armed
        case .recording: connectionState = .recording
        case .transcribing: connectionState = .transcribing
        }
        liveText = state.liveText
        if state.levels.count == 7 {
            levels = state.levels
        }
        detectedLanguage = state.detectedLanguage
        languageCode = state.languageCode
        translationTargetCode = state.translationTargetCode
        remainingStandbySeconds = state.remainingStandbySeconds
        errorMessage = state.errorMessage

        if deliverFinal,
           state.finalSequence > lastDeliveredSequence,
           let finalText = state.finalText,
           !finalText.isEmpty {
            lastDeliveredSequence = state.finalSequence
            onInsertText?(finalText)
        }
    }

    private func sendRequest(
        method: String,
        path: String,
        body: Data?,
        useLongTimeout: Bool
    ) async throws -> KeyboardBridgeState {
        guard let url = URL(string: "http://127.0.0.1:\(snapshot.port)\(path)") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(snapshot.token, forHTTPHeaderField: "X-Vokel-Token")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let session = useLongTimeout ? longSession : quickSession
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(KeyboardBridgeState.self, from: data)
    }
}
