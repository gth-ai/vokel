import Foundation
import TinyASR

enum TinyASRError: LocalizedError {
    case missingResource(String)
    case modelLoadFailed(String)
    case decodeFailed(String)
    case emptyAudio

    var errorDescription: String? {
        switch self {
        case .missingResource(let name):
            return L10n.tr("error.tinyasr.missing", name)
        case .modelLoadFailed(let reason):
            return L10n.tr("error.tinyasr.load", reason)
        case .decodeFailed(let reason):
            return L10n.tr("error.tinyasr.decode", reason)
        case .emptyAudio:
            return L10n.tr("error.tinyasr.empty")
        }
    }
}

struct TinyASRResult: Sendable {
    let text: String
    let resolvedLanguage: String
    let detectedConfidence: Float?
    let processingSeconds: Double
}

struct LiveTranscriptUpdate: Sendable, Equatable {
    let committedText: String
    let partialText: String
    let resolvedLanguage: String
    let didRefineCommit: Bool

    var combinedText: String {
        let c = committedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let p = partialText.trimmingCharacters(in: .whitespacesAndNewlines)
        if c.isEmpty { return p }
        if p.isEmpty { return c }
        let sep = TinyASRFormatter.isSpacelessLanguage(resolvedLanguage) ? "" : " "
        return c + sep + p
    }
}

enum TinyASRFormatter {
    static func isSpacelessLanguage(_ code: String) -> Bool {
        let noSpace: Set<String> = ["zh", "ja", "yue", "th", "lo", "km", "my"]
        return noSpace.contains(String(code.prefix(2)).lowercased())
    }

    static func appendWordObjects(_ arr: [[String: Any]], into pieces: inout [String]) {
        for obj in arr {
            guard let token = obj["text"] as? String, !token.isEmpty else { continue }
            let join = (obj["join"] as? Bool) ?? false
            if join, !pieces.isEmpty {
                pieces[pieces.count - 1] += token
            } else {
                pieces.append(token)
            }
        }
    }

    static func format(pieces: [String], languageCode: String) -> String {
        let sep = isSpacelessLanguage(languageCode) ? "" : " "
        return pieces.joined(separator: sep)
            .replacingOccurrences(of: " \n", with: "\n")
            .replacingOccurrences(of: "\n ", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Applies a JSON event batch from `tinyasr_session_push` / `tinyasr_session_finish`.
    /// Returns `true` if a `commit` or `replace` continuous-refinement event updated committed words.
    static func applySessionEventsJSON(
        _ json: String,
        committed: inout [String],
        open: inout [String],
        tail: inout [String]
    ) -> Bool {
        guard let data = json.data(using: .utf8),
              let events = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return false
        }
        var didRefine = false
        for event in events {
            guard let type = event["type"] as? String else { continue }
            switch type {
            case "commit":
                if let words = event["words"] as? [[String: Any]], !words.isEmpty {
                    appendWordObjects(words, into: &committed)
                    didRefine = true
                }
            case "replace":
                if let words = event["words"] as? [[String: Any]] {
                    var replaced: [String] = []
                    appendWordObjects(words, into: &replaced)
                    committed = replaced
                    open.removeAll(keepingCapacity: true)
                    tail.removeAll(keepingCapacity: true)
                    didRefine = true
                }
            case "partial":
                var nextOpen: [String] = []
                var nextTail: [String] = []
                if let openWords = event["open"] as? [[String: Any]] {
                    appendWordObjects(openWords, into: &nextOpen)
                }
                if let tailWords = event["tail"] as? [[String: Any]] {
                    appendWordObjects(tailWords, into: &nextTail)
                }
                open = nextOpen
                tail = nextTail
            default:
                break
            }
        }
        return didRefine
    }
}

/// Thread-safe actor owning TinyASR and TinyLID C pointers.
/// Supports both real-time streaming sessions (with continuous beam-search commit refinement)
/// and full-context chunked file decoding.
actor TinyASREngine {
    private var loadedPackName: String?
    private var models: OpaquePointer?
    private var lidModel: OpaquePointer?
    private let fileBeam: UInt32 = 12
    private let liveBeam: UInt32 = 8
    private let modelsDirectory: URL

    // Active live streaming session state
    private var liveSession: OpaquePointer?
    private var liveLanguageCode: String?
    private var liveCommitted: [String] = []
    private var liveOpen: [String] = []
    private var liveTail: [String] = []
    private var awaitingAutoLID = false
    private var pendingAutoBuffer: [Float] = []
    private var pendingAutoFallback = "fr"
    private var pendingAutoContext: String?
    private var pendingAutoVocabulary: [String] = []

    init(modelsDirectory: URL? = nil) {
        if let modelsDirectory {
            self.modelsDirectory = modelsDirectory
        } else if let bundled = Bundle.main.url(forResource: "models", withExtension: nil) {
            self.modelsDirectory = bundled
        } else {
            self.modelsDirectory = Bundle.main.bundleURL.appendingPathComponent("models", isDirectory: true)
        }
    }

    deinit {
        if let s = liveSession { tinyasr_session_free(s) }
        if let m = models { tinyasr_free(m) }
        if let lid = lidModel { tinylid_free(lid) }
    }

    nonisolated static var performanceCoreCount: Int {
        Int(td_performance_core_count())
    }

    nonisolated static var libraryVersion: Int {
        Int(tinyasr_version())
    }

    private func resourceURL(_ filename: String) throws -> URL {
        let url = modelsDirectory.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw TinyASRError.missingResource(filename)
        }
        return url
    }

    private func ensureLIDLoaded() throws -> OpaquePointer {
        if let lid = lidModel { return lid }
        let lidURL = try resourceURL("tinylid.bin")
        let vadURL = try resourceURL("silero_vad.onnx")
        let lidData = try Data(contentsOf: lidURL)
        let vadData = try Data(contentsOf: vadURL)

        guard let loaded = lidData.withUnsafeBytes({ ptr -> OpaquePointer? in
            guard let base = ptr.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return tinylid_load(base, lidData.count)
        }) else {
            throw TinyASRError.modelLoadFailed("tinylid.bin invalide")
        }

        vadData.withUnsafeBytes { ptr in
            if let base = ptr.bindMemory(to: UInt8.self).baseAddress {
                _ = tinylid_set_vad(loaded, base, vadData.count)
            }
        }
        td_tinylid_configure_gcd(loaded)
        lidModel = loaded
        return loaded
    }

    private func ensurePackLoaded(_ packName: String) throws -> OpaquePointer {
        if loadedPackName == packName, let m = models {
            return m
        }
        // Always free any live session referencing the previous model before freeing the model.
        if let s = liveSession {
            tinyasr_session_free(s)
            liveSession = nil
        }
        if let existing = models {
            tinyasr_free(existing)
            models = nil
            loadedPackName = nil
        }

        let tzfURL = try resourceURL("\(packName).tzf")
        let vadURL = try resourceURL("silero_vad.onnx")
        let paraURL = modelsDirectory.appendingPathComponent("tinypar.tpar")

        var err = [CChar](repeating: 0, count: 512)
        guard let loaded = tinyasr_load_file(tzfURL.path, vadURL.path, &err, err.count) else {
            throw TinyASRError.modelLoadFailed(String(cString: err))
        }

        if FileManager.default.fileExists(atPath: paraURL.path) {
            var paraErr = [CChar](repeating: 0, count: 512)
            _ = tinyasr_set_para_file(loaded, paraURL.path, &paraErr, paraErr.count)
        }

        td_tinyasr_configure_gcd(loaded)
        models = loaded
        loadedPackName = packName
        return loaded
    }

    func prewarm(language: DictationLanguage) throws {
        if language == .auto {
            _ = try ensureLIDLoaded()
            _ = try ensurePackLoaded("fr-de")
        } else if let pack = language.modelPackName {
            _ = try ensurePackLoaded(pack)
        }
    }

    func detectLanguage(samples: [Float], candidates: String = "fr,en", fallback: String = "fr") throws -> (code: String, confidence: Float?) {
        guard !samples.isEmpty else { return (fallback, nil) }
        let lid = try ensureLIDLoaded()
        var langBuf = [CChar](repeating: 0, count: 32)
        var prob: Float = 0
        let status = samples.withUnsafeBufferPointer { buf in
            tinylid_detect(lid, buf.baseAddress, buf.count, candidates, &langBuf, langBuf.count, &prob)
        }
        if status == 1 {
            let detected = String(cString: langBuf).lowercased()
            if !detected.isEmpty {
                return (detected, prob)
            }
        }
        return (fallback, nil)
    }

    // MARK: - Real-time Streaming Session (continuous beam-search refinement)

    private func resetLiveState() {
        if let s = liveSession {
            tinyasr_session_free(s)
            liveSession = nil
        }
        liveLanguageCode = nil
        liveCommitted.removeAll(keepingCapacity: false)
        liveOpen.removeAll(keepingCapacity: false)
        liveTail.removeAll(keepingCapacity: false)
        awaitingAutoLID = false
        pendingAutoBuffer.removeAll(keepingCapacity: false)
    }

    private func openLiveSession(
        resolvedCode: String,
        contextText: String?,
        vocabulary: [String]
    ) throws {
        let packName = DictationLanguage.modelPack(forResolvedCode: resolvedCode)
        let model = try ensurePackLoaded(packName)

        var err = [CChar](repeating: 0, count: 512)
        guard let session = tinyasr_session_new(model, resolvedCode, nil, liveBeam, 0, &err, err.count) else {
            throw TinyASRError.decodeFailed(String(cString: err))
        }

        let trimmedContext = contextText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let ctxArg = (trimmedContext?.isEmpty ?? true) ? nil : String(trimmedContext!.suffix(500))
        let vocabArg = vocabulary.isEmpty ? nil : vocabulary.joined(separator: "\n")
        if ctxArg != nil || vocabArg != nil {
            tinyasr_session_set_context(session, nil, ctxArg, vocabArg, 0)
        }

        liveSession = session
        liveLanguageCode = resolvedCode

        let lead = [Float](repeating: 0, count: 3200) // 0.2 s lead silence
        lead.withUnsafeBufferPointer { buf in
            _ = tinyasr_session_push(session, buf.baseAddress, buf.count)
        }
    }

    func startLiveSession(
        language: DictationLanguage,
        autoFallbackCode: String = "fr",
        contextText: String? = nil,
        vocabulary: [String] = []
    ) throws -> String? {
        resetLiveState()

        if language == .auto {
            _ = try ensureLIDLoaded()
            awaitingAutoLID = true
            pendingAutoFallback = autoFallbackCode
            pendingAutoContext = contextText
            pendingAutoVocabulary = vocabulary
            return nil
        }

        try openLiveSession(resolvedCode: language.rawValue, contextText: contextText, vocabulary: vocabulary)
        return language.rawValue
    }

    func pushLiveAudio(_ samples: [Float]) throws -> LiveTranscriptUpdate? {
        guard !samples.isEmpty else { return nil }

        if awaitingAutoLID {
            pendingAutoBuffer.append(contentsOf: samples)
            let hasEnoughForFastLID = pendingAutoBuffer.count >= 24_000 && hasSpeechEnergy(pendingAutoBuffer)
            let reachedMaxWait = pendingAutoBuffer.count >= 40_000
            guard hasEnoughForFastLID || reachedMaxWait else {
                return nil
            }

            let detected = try detectLanguage(
                samples: pendingAutoBuffer,
                candidates: "fr,en",
                fallback: pendingAutoFallback
            )
            awaitingAutoLID = false
            try openLiveSession(
                resolvedCode: detected.code,
                contextText: pendingAutoContext,
                vocabulary: pendingAutoVocabulary
            )
            let replay = pendingAutoBuffer
            pendingAutoBuffer.removeAll(keepingCapacity: false)
            return pushToOpenSession(replay)
        }

        return pushToOpenSession(samples)
    }

    private func pushToOpenSession(_ samples: [Float]) -> LiveTranscriptUpdate? {
        guard let session = liveSession, let lang = liveLanguageCode, !samples.isEmpty else {
            return nil
        }
        var didRefine = false
        let step = 8000 // 0.5 s max per C call for timely intermediate events
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            var offset = 0
            while offset < buf.count {
                let count = min(step, buf.count - offset)
                if let raw = tinyasr_session_push(session, base + offset, count) {
                    let json = String(cString: raw)
                    if TinyASRFormatter.applySessionEventsJSON(
                        json,
                        committed: &liveCommitted,
                        open: &liveOpen,
                        tail: &liveTail
                    ) {
                        didRefine = true
                    }
                }
                offset += count
            }
        }
        return makeLiveSnapshot(lang: lang, didRefineCommit: didRefine)
    }

    func finishLiveSession(
        allCapturedSamples: [Float],
        language: DictationLanguage,
        autoFallbackCode: String = "fr",
        contextText: String? = nil,
        vocabulary: [String] = []
    ) throws -> TinyASRResult {
        let started = CFAbsoluteTimeGetCurrent()

        if let session = liveSession, let lang = liveLanguageCode {
            let tailSilence = [Float](repeating: 0, count: 9600) // 0.6 s trailing silence
            tailSilence.withUnsafeBufferPointer { buf in
                if let raw = tinyasr_session_push(session, buf.baseAddress, buf.count) {
                    _ = TinyASRFormatter.applySessionEventsJSON(
                        String(cString: raw),
                        committed: &liveCommitted,
                        open: &liveOpen,
                        tail: &liveTail
                    )
                }
            }
            if let raw = tinyasr_session_finish(session) {
                _ = TinyASRFormatter.applySessionEventsJSON(
                    String(cString: raw),
                    committed: &liveCommitted,
                    open: &liveOpen,
                    tail: &liveTail
                )
            }
            let committedText = TinyASRFormatter.format(pieces: liveCommitted, languageCode: lang)
            let residualPartial = TinyASRFormatter.format(pieces: liveOpen + liveTail, languageCode: lang)
            let finalLive = committedText.isEmpty ? residualPartial : committedText
            resetLiveState()

            if !finalLive.isEmpty {
                return TinyASRResult(
                    text: finalLive,
                    resolvedLanguage: lang,
                    detectedConfidence: nil,
                    processingSeconds: CFAbsoluteTimeGetCurrent() - started
                )
            }
        } else {
            resetLiveState()
        }

        // Fallback for very short clips (< 1.5 s in Auto mode) or empty live tail: full-context pass.
        return try transcribe(
            samples: allCapturedSamples,
            language: language,
            autoFallbackCode: autoFallbackCode,
            contextText: contextText,
            vocabulary: vocabulary
        )
    }

    func cancelLiveSession() {
        resetLiveState()
    }

    private func makeLiveSnapshot(lang: String, didRefineCommit: Bool) -> LiveTranscriptUpdate {
        let committedText = TinyASRFormatter.format(pieces: liveCommitted, languageCode: lang)
        let partialText = TinyASRFormatter.format(pieces: liveOpen + liveTail, languageCode: lang)
        return LiveTranscriptUpdate(
            committedText: committedText,
            partialText: partialText,
            resolvedLanguage: lang,
            didRefineCommit: didRefineCommit
        )
    }

    private func hasSpeechEnergy(_ samples: [Float]) -> Bool {
        guard !samples.isEmpty else { return false }
        var sum: Float = 0
        for s in samples { sum += s * s }
        let rms = sqrt(sum / Float(samples.count))
        return rms > 0.008
    }

    // MARK: - Full-context Chunked File Transcription

    func transcribe(
        samples: [Float],
        language: DictationLanguage,
        autoFallbackCode: String = "fr",
        contextText: String? = nil,
        vocabulary: [String] = []
    ) throws -> TinyASRResult {
        guard !samples.isEmpty else { throw TinyASRError.emptyAudio }
        let started = CFAbsoluteTimeGetCurrent()

        let resolvedCode: String
        let confidence: Float?
        if language == .auto {
            let detected = try detectLanguage(samples: samples, candidates: "fr,en", fallback: autoFallbackCode)
            resolvedCode = detected.code
            confidence = detected.confidence
        } else {
            resolvedCode = language.rawValue
            confidence = nil
        }

        let packName = DictationLanguage.modelPack(forResolvedCode: resolvedCode)
        let model = try ensurePackLoaded(packName)

        var err = [CChar](repeating: 0, count: 512)
        guard let fileDecoder = tinyasr_file_new(model, resolvedCode, fileBeam, &err, err.count) else {
            throw TinyASRError.decodeFailed(String(cString: err))
        }
        defer { tinyasr_file_free(fileDecoder) }

        let trimmedContext = contextText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let ctxArg = (trimmedContext?.isEmpty ?? true) ? nil : String(trimmedContext!.suffix(500))
        let vocabArg = vocabulary.isEmpty ? nil : vocabulary.joined(separator: "\n")
        if ctxArg != nil || vocabArg != nil {
            tinyasr_file_set_context(fileDecoder, nil, ctxArg, vocabArg, 0)
        }

        var pieces: [String] = []
        func drainPieces() {
            while let rawJSON = tinyasr_file_next(fileDecoder) {
                let s = String(cString: rawJSON)
                guard let data = s.data(using: .utf8),
                      let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                    continue
                }
                TinyASRFormatter.appendWordObjects(arr, into: &pieces)
            }
        }

        let lead = [Float](repeating: 0, count: 4800)   // 0.3 s
        lead.withUnsafeBufferPointer { buf in
            tinyasr_file_push(fileDecoder, buf.baseAddress, buf.count)
        }

        let chunkSize = 80_000 // 5.0 s at 16 kHz
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            var offset = 0
            while offset < buf.count {
                let count = min(chunkSize, buf.count - offset)
                tinyasr_file_push(fileDecoder, base + offset, count)
                drainPieces()
                offset += count
            }
        }

        let tail = [Float](repeating: 0, count: 9600)   // 0.6 s
        tail.withUnsafeBufferPointer { buf in
            tinyasr_file_push(fileDecoder, buf.baseAddress, buf.count)
        }
        tinyasr_file_finish(fileDecoder)
        drainPieces()

        let joined = TinyASRFormatter.format(pieces: pieces, languageCode: resolvedCode)
        let elapsed = CFAbsoluteTimeGetCurrent() - started
        return TinyASRResult(
            text: joined,
            resolvedLanguage: resolvedCode,
            detectedConfidence: confidence,
            processingSeconds: elapsed
        )
    }
}
