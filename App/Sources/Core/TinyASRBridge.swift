import AVFoundation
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
    let segments: [MeetingSegment]
    let timedWords: [TimedASRWord]

    init(
        text: String,
        resolvedLanguage: String,
        detectedConfidence: Float?,
        processingSeconds: Double,
        segments: [MeetingSegment] = [],
        timedWords: [TimedASRWord] = []
    ) {
        self.text = text
        self.resolvedLanguage = resolvedLanguage
        self.detectedConfidence = detectedConfidence
        self.processingSeconds = processingSeconds
        self.segments = segments
        self.timedWords = timedWords
    }
}

struct LiveTranscriptUpdate: Sendable, Equatable {
    let committedText: String
    let partialText: String
    let resolvedLanguage: String
    let didRefineCommit: Bool
    let newCommittedDelta: String?
    let didSwitchLanguage: Bool
    let canonicalSegments: [MeetingSegment]

    init(
        committedText: String,
        partialText: String,
        resolvedLanguage: String,
        didRefineCommit: Bool,
        newCommittedDelta: String? = nil,
        didSwitchLanguage: Bool = false,
        canonicalSegments: [MeetingSegment] = []
    ) {
        self.committedText = committedText
        self.partialText = partialText
        self.resolvedLanguage = resolvedLanguage
        self.didRefineCommit = didRefineCommit
        self.newCommittedDelta = newCommittedDelta
        self.didSwitchLanguage = didSwitchLanguage
        self.canonicalSegments = canonicalSegments
    }

    var combinedText: String {
        let c = committedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let p = partialText.trimmingCharacters(in: .whitespacesAndNewlines)
        if c.isEmpty { return p }
        if p.isEmpty { return c }
        let sep = TinyASRFormatter.isSpacelessLanguage(resolvedLanguage) ? "" : " "
        return c + sep + p
    }
}

struct TimedASRWord: Sendable, Equatable {
    let text: String
    let start: Double?
    let end: Double?
    let join: Bool
}

struct SessionEventMetrics: Sendable {
    let didRefineCommit: Bool
    let didReplaceCommitted: Bool
    let sawEndOfUtterance: Bool
    let commitStartTime: Double?
    let latestCommittedEndTime: Double?
    let committedDeltaPieces: [String]
    let committedDeltaWords: [TimedASRWord]
    let replacementWords: [TimedASRWord]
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
        applySessionEventsTimed(json, committed: &committed, open: &open, tail: &tail).didRefineCommit
    }

    static func parseWordObjects(_ arr: [[String: Any]]) -> [TimedASRWord] {
        arr.compactMap { obj -> TimedASRWord? in
            guard let token = obj["text"] as? String, !token.isEmpty else { return nil }
            let join = (obj["join"] as? Bool) ?? false
            let start = extractDouble(obj["start"])
            let end = extractDouble(obj["end"])
            return TimedASRWord(text: token, start: start, end: end, join: join)
        }
    }

    /// Reconstructs granular clickable timed `MeetingSegment`s from word-level TinyASR output
    /// (preserving sentence/paragraph breaks, acoustic pauses, and bounding segment length to ~15–25 s
    /// so `replace` paragraph refinement never collapses a multi-hour meeting into a single segment at `00:00`).
    /// Interpolates missing word timestamps monotonically between valid anchors and supports synthetic pause-silence checkpoints.
    static func buildTimedSegments(
        from words: [TimedASRWord],
        languageCode: String,
        audioOffset: Double = 0,
        leadSilenceSeconds: Double = 0,
        syntheticSilenceCheckpoints: [(decoderTime: Double, cumulativeSilence: Double)] = [],
        maxSegmentDurationSeconds: Double = 25.0,
        maxSegmentCharacters: Int = 420,
        fallbackSpan: (start: Double, end: Double)? = nil
    ) -> [MeetingSegment] {
        guard !words.isEmpty else { return [] }

        func mapDecoderTime(_ raw: Double?) -> Double? {
            guard let raw, raw.isFinite else { return nil }
            var subtract = leadSilenceSeconds
            for cp in syntheticSilenceCheckpoints where raw >= cp.decoderTime {
                subtract = cp.cumulativeSilence
            }
            return max(0, audioOffset + max(0, raw - subtract))
        }

        // Pre-pass: resolve valid timestamps and linearly interpolate missing gaps between anchors so segments stay monotonic.
        var resolvedStarts: [Double?] = words.map { mapDecoderTime($0.start) }
        var resolvedEnds: [Double?] = words.map { mapDecoderTime($0.end) }
        let anchorIndices = resolvedStarts.indices.filter { resolvedStarts[$0] != nil }
        if !anchorIndices.isEmpty {
            // Backfill leading missing timestamps from first anchor
            if let firstAnchor = anchorIndices.first, let firstTime = resolvedStarts[firstAnchor], firstAnchor > 0 {
                let startFloor = fallbackSpan.map { min($0.start, firstTime) } ?? firstTime
                for i in 0..<firstAnchor {
                    let frac = Double(i) / Double(firstAnchor)
                    resolvedStarts[i] = startFloor + (firstTime - startFloor) * frac
                }
            }
            // Interpolate interior gaps between consecutive anchors
            if anchorIndices.count >= 2 {
                for aPos in 0..<(anchorIndices.count - 1) {
                    let left = anchorIndices[aPos]
                    let right = anchorIndices[aPos + 1]
                    guard right - left > 1,
                          let tL = resolvedStarts[left],
                          let tR = resolvedStarts[right] else { continue }
                    let safeRight = max(tL, tR)
                    let span = Double(right - left)
                    for i in (left + 1)..<right {
                        let frac = Double(i - left) / span
                        resolvedStarts[i] = tL + (safeRight - tL) * frac
                    }
                }
            }
            // Forward-fill trailing missing timestamps from last anchor
            if let lastAnchor = anchorIndices.last, let lastTime = resolvedStarts[lastAnchor], lastAnchor < words.count - 1 {
                let endCeil = max(lastTime, resolvedEnds[lastAnchor] ?? fallbackSpan?.end ?? lastTime)
                let rem = Double(words.count - lastAnchor)
                for i in (lastAnchor + 1)..<words.count {
                    let frac = Double(i - lastAnchor) / rem
                    resolvedStarts[i] = lastTime + (endCeil - lastTime) * frac
                }
            }
            // Guarantee monotonicity across resolved start/end arrays
            var runningMax: Double = 0
            for i in words.indices {
                if let s = resolvedStarts[i] {
                    let monoS = max(runningMax, s)
                    resolvedStarts[i] = monoS
                    runningMax = monoS
                    if let e = resolvedEnds[i] {
                        let monoE = max(monoS, e)
                        resolvedEnds[i] = monoE
                        runningMax = max(runningMax, monoE)
                    } else {
                        resolvedEnds[i] = monoS
                    }
                }
            }
        }

        let sentenceEnds = CharacterSet(charactersIn: ".?!。？！")
        var segments: [MeetingSegment] = []
        var bufPieces: [String] = []
        var bufStart: Double?
        var bufEnd: Double?
        var bufWordStartIndex = 0
        var lastEmittedTimestamp: Double = 0

        func flush(nextWordIndex: Int) {
            let text = format(pieces: bufPieces, languageCode: languageCode)
            guard !text.isEmpty else {
                bufPieces.removeAll(keepingCapacity: true)
                bufStart = nil
                bufEnd = nil
                bufWordStartIndex = nextWordIndex
                return
            }
            let ts: Double
            let endTS: Double?
            if let s = bufStart {
                ts = max(lastEmittedTimestamp, s)
                endTS = bufEnd.map { max(ts, $0) }
            } else if let span = fallbackSpan, words.count > 0 {
                let startFrac = Double(bufWordStartIndex) / Double(words.count)
                let endFrac = Double(nextWordIndex) / Double(words.count)
                let duration = max(0, span.end - span.start)
                ts = max(lastEmittedTimestamp, span.start + duration * startFrac)
                endTS = max(ts, span.start + duration * endFrac)
            } else {
                ts = max(lastEmittedTimestamp, max(0, audioOffset))
                endTS = nil
            }
            lastEmittedTimestamp = ts
            segments.append(MeetingSegment(
                timestamp: ts,
                endTimestamp: endTS,
                text: text,
                languageCode: languageCode,
                kind: .speech
            ))
            bufPieces.removeAll(keepingCapacity: true)
            bufStart = nil
            bufEnd = nil
            bufWordStartIndex = nextWordIndex
        }

        var currentCharEstimate = 0
        for (idx, word) in words.enumerated() {
            let wordStart = resolvedStarts[idx]
            let wordEnd = resolvedEnds[idx] ?? wordStart
            let hasParagraphBreak = word.text.contains("\n")
            if hasParagraphBreak {
                let parts = word.text.components(separatedBy: .newlines)
                if let first = parts.first, !first.isEmpty {
                    if word.join, !bufPieces.isEmpty {
                        bufPieces[bufPieces.count - 1] += first
                    } else {
                        bufPieces.append(first)
                    }
                    if bufStart == nil { bufStart = wordStart }
                    if let e = wordEnd { bufEnd = e }
                }
                flush(nextWordIndex: idx + 1)
                currentCharEstimate = 0
                let tail = parts.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespaces)
                if !tail.isEmpty {
                    bufPieces.append(tail)
                    bufStart = wordStart
                    bufEnd = wordEnd
                    currentCharEstimate = tail.count
                }
                continue
            }

            // Split unconditionally on clear acoustic pauses (>= 1.8 s gap) regardless of short reply length.
            if let prevEnd = bufEnd, let ws = wordStart, !bufPieces.isEmpty, (ws - prevEnd) >= 1.8 {
                flush(nextWordIndex: idx)
                currentCharEstimate = 0
            }

            if word.join, !bufPieces.isEmpty {
                bufPieces[bufPieces.count - 1] += word.text
            } else {
                bufPieces.append(word.text)
            }
            if bufStart == nil { bufStart = wordStart }
            if let wordEnd { bufEnd = wordEnd }
            currentCharEstimate += word.text.count + 1

            let segDuration: Double = {
                guard let s = bufStart, let e = bufEnd else { return 0 }
                return max(0, e - s)
            }()
            let endsSentence = word.text.unicodeScalars.last.map { sentenceEnds.contains($0) } ?? false

            let shouldSplitAtSentence = endsSentence && (segDuration >= 12.0 || currentCharEstimate >= 220)
            let hitHardCap = (segDuration >= maxSegmentDurationSeconds) || currentCharEstimate >= maxSegmentCharacters

            if shouldSplitAtSentence || hitHardCap {
                flush(nextWordIndex: idx + 1)
                currentCharEstimate = 0
            }
        }

        flush(nextWordIndex: words.count)
        return segments
    }

    /// Parses TinyASR streaming events including native word `start`/`end` timestamps and `eou` turn boundaries.
    static func applySessionEventsTimed(
        _ json: String,
        committed: inout [String],
        open: inout [String],
        tail: inout [String],
        maxEndTime: Double? = nil
    ) -> SessionEventMetrics {
        guard let data = json.data(using: .utf8),
              let events = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return SessionEventMetrics(
                didRefineCommit: false,
                didReplaceCommitted: false,
                sawEndOfUtterance: false,
                commitStartTime: nil,
                latestCommittedEndTime: nil,
                committedDeltaPieces: [],
                committedDeltaWords: [],
                replacementWords: []
            )
        }
        var didRefine = false
        var didReplace = false
        var sawEOU = false
        var firstCommitStart: Double?
        var latestEnd: Double?
        var deltaPieces: [String] = []
        var deltaWords: [TimedASRWord] = []
        var replaceWords: [TimedASRWord] = []

        for event in events {
            guard let type = event["type"] as? String else { continue }
            switch type {
            case "commit":
                if let words = event["words"] as? [[String: Any]], !words.isEmpty {
                    let filtered = filterWords(words, maxEndTime: maxEndTime)
                    guard !filtered.isEmpty else { continue }
                    if firstCommitStart == nil, let start = extractDouble(filtered.first?["start"]) {
                        firstCommitStart = start
                    }
                    if let end = extractDouble(filtered.last?["end"]) {
                        latestEnd = max(latestEnd ?? end, end)
                    }
                    appendWordObjects(filtered, into: &committed)
                    appendWordObjects(filtered, into: &deltaPieces)
                    deltaWords.append(contentsOf: parseWordObjects(filtered))
                    didRefine = true
                }
            case "replace":
                if let words = event["words"] as? [[String: Any]] {
                    let filtered = filterWords(words, maxEndTime: maxEndTime)
                    var replaced: [String] = []
                    appendWordObjects(filtered, into: &replaced)
                    if let start = extractDouble(filtered.first?["start"]) {
                        firstCommitStart = firstCommitStart ?? start
                    }
                    if let end = extractDouble(filtered.last?["end"]) {
                        latestEnd = max(latestEnd ?? end, end)
                    }
                    committed = replaced
                    open.removeAll(keepingCapacity: true)
                    tail.removeAll(keepingCapacity: true)
                    deltaPieces = replaced
                    deltaWords.removeAll(keepingCapacity: true)
                    replaceWords = parseWordObjects(filtered)
                    didRefine = true
                    didReplace = true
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
            case "eou":
                let prob = extractDouble(event["p"]) ?? 0
                if prob > 0.5 {
                    sawEOU = true
                }
            default:
                break
            }
        }
        return SessionEventMetrics(
            didRefineCommit: didRefine,
            didReplaceCommitted: didReplace,
            sawEndOfUtterance: sawEOU,
            commitStartTime: firstCommitStart,
            latestCommittedEndTime: latestEnd,
            committedDeltaPieces: deltaPieces,
            committedDeltaWords: deltaWords,
            replacementWords: replaceWords
        )
    }

    private static func filterWords(_ words: [[String: Any]], maxEndTime: Double?) -> [[String: Any]] {
        guard let maxEndTime else { return words }
        return words.filter { obj in
            guard let start = extractDouble(obj["start"]) else { return true }
            return start < maxEndTime
        }
    }

    private static func extractDouble(_ raw: Any?) -> Double? {
        if let d = raw as? Double { return d }
        if let n = raw as? NSNumber { return n.doubleValue }
        return nil
    }
}

/// Thread-safe actor owning TinyASR and TinyLID C pointers.
/// Shared across Dictate and Meeting controllers so the ~70 MB multi-pack model cache is never duplicated.
actor TinyASREngine {
    static let shared = TinyASREngine()

    private var loadedPacks: [String: OpaquePointer] = [:]
    private var lidModel: OpaquePointer?
    private let fileBeam: UInt32 = 12
    private let liveBeam: UInt32 = 8
    private let leadSilenceSeconds: Double = 0.2
    private let modelsDirectory: URL

    // Active live streaming session state
    private var liveSession: OpaquePointer?
    private var liveLanguageCode: String?
    private var liveCommitted: [String] = []
    private var liveOpen: [String] = []
    private var liveTail: [String] = []
    private var lastEmittedCommittedSnapshot = ""

    // Canonical segment timeline (single source of truth shared by live preview, history, and export)
    private var archivedSegments: [MeetingSegment] = []
    private var currentSessionSegments: [MeetingSegment] = []
    private var sessionAudioOffsetSeconds: Double = 0
    private var totalAudioSamplesReceived: Int64 = 0
    private var currentSessionSamplesPushed: Int64 = 0
    private var currentSessionSyntheticSilenceSeconds: Double = 0
    private var syntheticSilenceCheckpoints: [(decoderTime: Double, cumulativeSilence: Double)] = []

    // Initial Auto-LID staging (waits for actual speech before locking language)
    private var awaitingAutoLID = false
    private var pendingAutoBuffer: [Float] = []
    private var pendingAutoSpeechSamples: Int = 0
    private var pendingAutoFallback = "fr"
    private var pendingAutoContext: String?
    private var pendingAutoVocabulary: [String] = []

    // Multilingual continuous code-switching state with 2-probe hysteresis (Meeting Mode Auto)
    private var liveCandidateCodes: [String] = ["fr", "en"]
    private var liveContinuousSwitching = false
    private var activeTurnSamples: [Float] = []
    private var activeTurnStartGlobalSeconds: Double = 0
    private var activeTurnStartInSessionSeconds: Double = 0
    private var samplesSinceLastLIDProbe = 0
    private var trailingSilenceSamples = 0
    private var turnHadSpeech = false
    private var sawRecentEOU = false
    private var pendingSwitchCandidateCode: String?
    private var pendingSwitchAgreementCount = 0
    private var lastSwitchAudioSeconds: Double = -100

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
        for m in loadedPacks.values { tinyasr_free(m) }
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
        if let existing = loadedPacks[packName] {
            return existing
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
        loadedPacks[packName] = loaded
        return loaded
    }

    func prewarm(language: DictationLanguage, candidateCodes: [String] = []) throws {
        if language == .auto {
            _ = try ensureLIDLoaded()
            let packs = Set((candidateCodes.isEmpty ? ["fr", "en"] : candidateCodes).map { DictationLanguage.modelPack(forResolvedCode: $0) })
            for pack in packs {
                _ = try ensurePackLoaded(pack)
            }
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

    // MARK: - Real-time Streaming Session (transactional C lifecycle, native word timestamps, lossless code-switching)

    private func resetLiveState() {
        if let s = liveSession {
            tinyasr_session_free(s)
            liveSession = nil
        }
        liveLanguageCode = nil
        liveCommitted.removeAll(keepingCapacity: false)
        liveOpen.removeAll(keepingCapacity: false)
        liveTail.removeAll(keepingCapacity: false)
        lastEmittedCommittedSnapshot = ""
        archivedSegments.removeAll(keepingCapacity: false)
        currentSessionSegments.removeAll(keepingCapacity: false)
        sessionAudioOffsetSeconds = 0
        totalAudioSamplesReceived = 0
        currentSessionSamplesPushed = 0
        currentSessionSyntheticSilenceSeconds = 0
        syntheticSilenceCheckpoints.removeAll(keepingCapacity: false)
        awaitingAutoLID = false
        pendingAutoBuffer.removeAll(keepingCapacity: false)
        pendingAutoSpeechSamples = 0
        liveCandidateCodes = ["fr", "en"]
        liveContinuousSwitching = false
        activeTurnSamples.removeAll(keepingCapacity: false)
        activeTurnStartGlobalSeconds = 0
        activeTurnStartInSessionSeconds = 0
        samplesSinceLastLIDProbe = 0
        trailingSilenceSamples = 0
        turnHadSpeech = false
        sawRecentEOU = false
        pendingSwitchCandidateCode = nil
        pendingSwitchAgreementCount = 0
        lastSwitchAudioSeconds = -100
    }

    /// Transactionally creates a new TinyASR session BEFORE freeing the outgoing one (prevents use-after-free).
    private func openLiveSession(
        resolvedCode: String,
        audioStartOffsetSeconds: Double,
        contextText: String?,
        vocabulary: [String]
    ) throws {
        let packName = DictationLanguage.modelPack(forResolvedCode: resolvedCode)
        let model = try ensurePackLoaded(packName)

        var err = [CChar](repeating: 0, count: 512)
        guard let newSession = tinyasr_session_new(model, resolvedCode, nil, liveBeam, 0, &err, err.count) else {
            throw TinyASRError.decodeFailed(String(cString: err))
        }

        // Per tinyasr.h: `title` has highest biasing priority -> pass personal vocabulary there,
        // and conversational context in `description`.
        let vocabArg = vocabulary.isEmpty ? nil : vocabulary.joined(separator: "\n")
        let trimmedContext = contextText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let ctxArg = (trimmedContext?.isEmpty ?? true) ? nil : String(trimmedContext!.suffix(500))
        if vocabArg != nil || ctxArg != nil {
            tinyasr_session_set_context(newSession, vocabArg, ctxArg, nil, 0)
        }

        // Commit swap: only free the previous session AFTER the new one is fully ready.
        let previousSession = liveSession
        liveSession = newSession
        liveLanguageCode = resolvedCode
        liveCommitted.removeAll(keepingCapacity: true)
        liveOpen.removeAll(keepingCapacity: true)
        liveTail.removeAll(keepingCapacity: true)
        currentSessionSegments.removeAll(keepingCapacity: true)
        lastEmittedCommittedSnapshot = ""
        sessionAudioOffsetSeconds = max(0, audioStartOffsetSeconds)
        currentSessionSamplesPushed = 0
        currentSessionSyntheticSilenceSeconds = leadSilenceSeconds
        syntheticSilenceCheckpoints = [(decoderTime: 0, cumulativeSilence: leadSilenceSeconds)]

        if let previousSession {
            tinyasr_session_free(previousSession)
        }

        let leadCount = Int(leadSilenceSeconds * 16_000.0)
        let lead = [Float](repeating: 0, count: leadCount)
        lead.withUnsafeBufferPointer { buf in
            _ = tinyasr_session_push(newSession, buf.baseAddress, buf.count)
        }
    }

    func startLiveSession(
        language: DictationLanguage,
        autoFallbackCode: String = "fr",
        candidateCodes: [String] = ["fr", "en"],
        continuousLanguageSwitching: Bool = false,
        contextText: String? = nil,
        vocabulary: [String] = []
    ) throws -> String? {
        resetLiveState()

        let normalizedCandidates = Self.normalizeCandidates(candidateCodes, fallback: autoFallbackCode)
        liveCandidateCodes = normalizedCandidates
        liveContinuousSwitching = (language == .auto) && continuousLanguageSwitching && normalizedCandidates.count >= 2
        pendingAutoFallback = normalizedCandidates.contains(autoFallbackCode) ? autoFallbackCode : normalizedCandidates[0]
        pendingAutoContext = contextText
        pendingAutoVocabulary = vocabulary

        if language == .auto {
            _ = try ensureLIDLoaded()
            if liveContinuousSwitching {
                let packs = Set(normalizedCandidates.map { DictationLanguage.modelPack(forResolvedCode: $0) })
                for pack in packs {
                    _ = try ensurePackLoaded(pack)
                }
            }
            awaitingAutoLID = true
            return nil
        }

        try openLiveSession(
            resolvedCode: language.rawValue,
            audioStartOffsetSeconds: 0,
            contextText: contextText,
            vocabulary: vocabulary
        )
        return language.rawValue
    }

    /// Flushes and cleanly resets the current acoustic turn on manual pause or phone interruption
    /// so post-call speech never merges acoustically with pre-call speech or stale LID buffers.
    func flushCurrentTurnOnPause() -> LiveTranscriptUpdate? {
        guard let session = liveSession, let lang = liveLanguageCode else {
            activeTurnSamples.removeAll(keepingCapacity: true)
            turnHadSpeech = false
            samplesSinceLastLIDProbe = 0
            pendingSwitchCandidateCode = nil
            pendingSwitchAgreementCount = 0
            return nil
        }

        let pauseSilence = [Float](repeating: 0, count: 11_200) // 0.7 s flush silence
        let decoderTimeBeforePause = currentSessionSyntheticSilenceSeconds + (Double(currentSessionSamplesPushed) / 16_000.0)
        var didRefine = false
        pauseSilence.withUnsafeBufferPointer { buf in
            if let raw = tinyasr_session_push(session, buf.baseAddress, buf.count) {
                let metrics = TinyASRFormatter.applySessionEventsTimed(
                    String(cString: raw),
                    committed: &liveCommitted,
                    open: &liveOpen,
                    tail: &liveTail
                )
                if metrics.didRefineCommit {
                    didRefine = true
                    recordCanonicalCommit(metrics: metrics, lang: lang)
                }
            }
        }
        currentSessionSyntheticSilenceSeconds += Double(pauseSilence.count) / 16_000.0
        syntheticSilenceCheckpoints.append((
            decoderTime: decoderTimeBeforePause + Double(pauseSilence.count) / 16_000.0,
            cumulativeSilence: currentSessionSyntheticSilenceSeconds
        ))
        activeTurnSamples.removeAll(keepingCapacity: true)
        turnHadSpeech = false
        samplesSinceLastLIDProbe = 0
        trailingSilenceSamples = 16_000
        sawRecentEOU = true
        pendingSwitchCandidateCode = nil
        pendingSwitchAgreementCount = 0
        return makeLiveSnapshot(lang: lang, didRefineCommit: didRefine, didSwitchLanguage: false)
    }

    private static func normalizeCandidates(_ codes: [String], fallback: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in codes {
            let code = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !code.isEmpty, code != "auto", DictationLanguage(rawValue: code) != nil else { continue }
            if seen.insert(code).inserted {
                result.append(code)
            }
        }
        if result.isEmpty {
            return [fallback == "auto" ? "fr" : fallback]
        }
        return result
    }

    func pushLiveAudio(_ samples: [Float]) throws -> LiveTranscriptUpdate? {
        guard !samples.isEmpty else { return nil }
        let chunkStartGlobalSeconds = Double(totalAudioSamplesReceived) / 16_000.0
        totalAudioSamplesReceived += Int64(samples.count)

        if awaitingAutoLID {
            let speechNow = hasSpeechEnergy(samples)
            if speechNow {
                pendingAutoSpeechSamples += samples.count
            }
            pendingAutoBuffer.append(contentsOf: samples)

            // Never lock the wrong language during leading silence before the user speaks!
            if pendingAutoSpeechSamples == 0 {
                if pendingAutoBuffer.count > 8_000 { // Keep only 0.5 s leading silence
                    pendingAutoBuffer.removeFirst(pendingAutoBuffer.count - 8_000)
                }
                return nil
            }

            let hasEnoughSpeech = pendingAutoSpeechSamples >= 19_200 // >= 1.2 s of real speech
            let reachedWindowWithSpeech = pendingAutoSpeechSamples >= 8_000 && pendingAutoBuffer.count >= 40_000
            guard hasEnoughSpeech || reachedWindowWithSpeech else {
                return nil
            }

            let candidatesCSV = liveCandidateCodes.joined(separator: ",")
            let detected = try detectLanguage(
                samples: pendingAutoBuffer,
                candidates: candidatesCSV,
                fallback: pendingAutoFallback
            )
            awaitingAutoLID = false
            let replay = pendingAutoBuffer
            let startOffset = max(0, (Double(totalAudioSamplesReceived) - Double(replay.count)) / 16_000.0)
            pendingAutoBuffer.removeAll(keepingCapacity: false)
            pendingAutoSpeechSamples = 0

            try openLiveSession(
                resolvedCode: detected.code,
                audioStartOffsetSeconds: startOffset,
                contextText: pendingAutoContext,
                vocabulary: pendingAutoVocabulary
            )
            if liveContinuousSwitching {
                activeTurnSamples = Array(replay.suffix(48_000))
                activeTurnStartGlobalSeconds = max(0, (Double(totalAudioSamplesReceived) - Double(activeTurnSamples.count)) / 16_000.0)
                activeTurnStartInSessionSeconds = 0
                turnHadSpeech = true
                samplesSinceLastLIDProbe = 0
                trailingSilenceSamples = 0
                lastSwitchAudioSeconds = startOffset
            }
            return pushToOpenSession(replay, didSwitchLanguage: false)
        }

        if liveContinuousSwitching, let currentLang = liveLanguageCode {
            if let switchedUpdate = try handleContinuousLanguageSwitching(
                incoming: samples,
                chunkStartGlobalSeconds: chunkStartGlobalSeconds,
                currentLang: currentLang
            ) {
                return switchedUpdate
            }
        }

        return pushToOpenSession(samples, didSwitchLanguage: false)
    }

    /// Monitors per-turn speech segments during a multilingual meeting and switches the active TinyASR
    /// session cleanly when `TinyLID` confirms a language change (2-probe hysteresis or >= 0.88 at pause/EOU).
    private func handleContinuousLanguageSwitching(
        incoming samples: [Float],
        chunkStartGlobalSeconds: Double,
        currentLang: String
    ) throws -> LiveTranscriptUpdate? {
        let speechNow = hasSpeechEnergy(samples)
        if speechNow {
            // A pause >= 0.4 s or a TinyASR end-of-utterance event cleanly starts a new candidate turn.
            if trailingSilenceSamples >= 6_400 || (sawRecentEOU && trailingSilenceSamples >= 3_200) {
                activeTurnSamples.removeAll(keepingCapacity: true)
                activeTurnStartGlobalSeconds = chunkStartGlobalSeconds
                activeTurnStartInSessionSeconds = currentSessionSyntheticSilenceSeconds + (Double(currentSessionSamplesPushed) / 16_000.0)
                samplesSinceLastLIDProbe = 0
                sawRecentEOU = false
                pendingSwitchCandidateCode = nil
                pendingSwitchAgreementCount = 0
            } else if activeTurnSamples.isEmpty {
                activeTurnStartGlobalSeconds = chunkStartGlobalSeconds
                activeTurnStartInSessionSeconds = currentSessionSyntheticSilenceSeconds + (Double(currentSessionSamplesPushed) / 16_000.0)
            }
            trailingSilenceSamples = 0
            turnHadSpeech = true
            activeTurnSamples.append(contentsOf: samples)
            if activeTurnSamples.count > 64_000 { // Keep bounded to latest 4.0 s of active speech
                let dropped = activeTurnSamples.count - 64_000
                activeTurnSamples.removeFirst(dropped)
                let droppedSec = Double(dropped) / 16_000.0
                activeTurnStartGlobalSeconds += droppedSec
                activeTurnStartInSessionSeconds += droppedSec
            }
            samplesSinceLastLIDProbe += samples.count
        } else {
            trailingSilenceSamples += samples.count
            // On a pause (~0.5 s) after a short turn, probe once before committing/resetting.
            if trailingSilenceSamples >= 8_000 && turnHadSpeech && activeTurnSamples.count >= 16_000 && samplesSinceLastLIDProbe >= 8_000 {
                if let switched = try probeAndSwitchIfNeeded(
                    currentLang: currentLang,
                    atTurnBoundary: true,
                    currentAudioSeconds: chunkStartGlobalSeconds
                ) {
                    return switched
                }
            }
        }

        // Mid-turn proactive LID probe once >= 1.25 s of speech accumulated in the current turn.
        if turnHadSpeech && activeTurnSamples.count >= 20_000 && samplesSinceLastLIDProbe >= 12_800 {
            let atBoundary = sawRecentEOU || (liveOpen.isEmpty && liveTail.isEmpty)
            if let switched = try probeAndSwitchIfNeeded(
                currentLang: currentLang,
                atTurnBoundary: atBoundary,
                currentAudioSeconds: chunkStartGlobalSeconds
            ) {
                return switched
            }
        }

        return nil
    }

    private func probeAndSwitchIfNeeded(
        currentLang: String,
        atTurnBoundary: Bool,
        currentAudioSeconds: Double
    ) throws -> LiveTranscriptUpdate? {
        samplesSinceLastLIDProbe = 0
        // Cooldown prevents rapid ping-ponging on loanwords or accents.
        guard (currentAudioSeconds - lastSwitchAudioSeconds) >= 1.2 else {
            return nil
        }

        let candidatesCSV = liveCandidateCodes.joined(separator: ",")
        let detected = try detectLanguage(
            samples: activeTurnSamples,
            candidates: candidatesCSV,
            fallback: currentLang
        )
        let prob = detected.confidence ?? 0
        guard detected.code != currentLang else {
            pendingSwitchCandidateCode = nil
            pendingSwitchAgreementCount = 0
            return nil
        }

        // Hysteresis: require 2 agreeing probes (>= 0.70) OR 1 very high confidence probe (>= 0.88) at a clean turn boundary.
        if pendingSwitchCandidateCode == detected.code {
            pendingSwitchAgreementCount += 1
        } else {
            pendingSwitchCandidateCode = detected.code
            pendingSwitchAgreementCount = 1
        }

        let confirmed = (pendingSwitchAgreementCount >= 2 && prob >= 0.70)
            || (atTurnBoundary && prob >= 0.88)
        guard confirmed else {
            return nil
        }

        // Lossless boundary flush: finalize outgoing session and keep ONLY words ending BEFORE the new speaker's turn
        // so prior uncommitted words are never dropped and new-speaker words are never duplicated.
        if let outgoing = liveSession {
            if let raw = tinyasr_session_finish(outgoing) {
                let cutoff = max(0, activeTurnStartInSessionSeconds - 0.05)
                let metrics = TinyASRFormatter.applySessionEventsTimed(
                    String(cString: raw),
                    committed: &liveCommitted,
                    open: &liveOpen,
                    tail: &liveTail,
                    maxEndTime: cutoff
                )
                if metrics.didRefineCommit {
                    recordCanonicalCommit(metrics: metrics, lang: currentLang)
                }
            }
        }

        // Remove any wrong-language segment committed during the new speaker's opening LID window
        // before archiving the outgoing language session.
        let pruneCutoff = max(0, activeTurnStartGlobalSeconds - 0.05)
        currentSessionSegments.removeAll { $0.timestamp >= pruneCutoff }

        // Archive all canonical segments produced by the outgoing language session.
        if !currentSessionSegments.isEmpty {
            archivedSegments.append(contentsOf: currentSessionSegments)
        } else {
            let fallbackText = TinyASRFormatter.format(pieces: liveCommitted, languageCode: currentLang)
            if !fallbackText.isEmpty && sessionAudioOffsetSeconds < pruneCutoff {
                archivedSegments.append(MeetingSegment(timestamp: sessionAudioOffsetSeconds, text: fallbackText, languageCode: currentLang))
            }
        }

        let replayAudio = activeTurnSamples
        let replayStartOffset = activeTurnStartGlobalSeconds

        try openLiveSession(
            resolvedCode: detected.code,
            audioStartOffsetSeconds: replayStartOffset,
            contextText: pendingAutoContext,
            vocabulary: pendingAutoVocabulary
        )

        lastSwitchAudioSeconds = currentAudioSeconds
        pendingSwitchCandidateCode = nil
        pendingSwitchAgreementCount = 0
        activeTurnSamples = Array(replayAudio.suffix(64_000))
        activeTurnStartGlobalSeconds = replayStartOffset
        activeTurnStartInSessionSeconds = leadSilenceSeconds
        samplesSinceLastLIDProbe = 0
        trailingSilenceSamples = 0
        sawRecentEOU = false
        return pushToOpenSession(replayAudio, didSwitchLanguage: true)
    }

    private func pushToOpenSession(_ samples: [Float], didSwitchLanguage: Bool) -> LiveTranscriptUpdate? {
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
                currentSessionSamplesPushed += Int64(count)
                if let raw = tinyasr_session_push(session, base + offset, count) {
                    let json = String(cString: raw)
                    let metrics = TinyASRFormatter.applySessionEventsTimed(
                        json,
                        committed: &liveCommitted,
                        open: &liveOpen,
                        tail: &liveTail
                    )
                    if metrics.sawEndOfUtterance {
                        sawRecentEOU = true
                    }
                    if metrics.didRefineCommit {
                        didRefine = true
                        recordCanonicalCommit(metrics: metrics, lang: lang)
                    }
                }
                offset += count
            }
        }
        if didRefine && liveContinuousSwitching && liveOpen.isEmpty && liveTail.isEmpty && trailingSilenceSamples >= 4_800 {
            activeTurnSamples.removeAll(keepingCapacity: true)
            turnHadSpeech = false
            samplesSinceLastLIDProbe = 0
            pendingSwitchCandidateCode = nil
            pendingSwitchAgreementCount = 0
        }
        return makeLiveSnapshot(lang: lang, didRefineCommit: didRefine, didSwitchLanguage: didSwitchLanguage)
    }

    private func recordCanonicalCommit(metrics: SessionEventMetrics, lang: String) {
        if metrics.didReplaceCommitted {
            let priorStart = currentSessionSegments.first?.timestamp
                ?? resolvedAudioTimestamp(wordStart: metrics.commitStartTime)
            let priorEnd = max(
                priorStart,
                currentSessionSegments.last?.endTimestamp
                    ?? currentSessionSegments.last?.timestamp
                    ?? resolvedAudioTimestamp(wordStart: metrics.latestCommittedEndTime)
            )
            // Preserve any `commit` words that arrived AFTER `replace` within the same JSON event batch.
            let combinedWords = metrics.replacementWords + metrics.committedDeltaWords
            let rebuilt = TinyASRFormatter.buildTimedSegments(
                from: combinedWords,
                languageCode: lang,
                audioOffset: sessionAudioOffsetSeconds,
                leadSilenceSeconds: leadSilenceSeconds,
                syntheticSilenceCheckpoints: syntheticSilenceCheckpoints,
                fallbackSpan: (start: priorStart, end: priorEnd)
            )
            if !rebuilt.isEmpty {
                currentSessionSegments = rebuilt
            } else {
                let replacedText = TinyASRFormatter.format(pieces: liveCommitted, languageCode: lang)
                guard !replacedText.isEmpty else { return }
                currentSessionSegments = [
                    MeetingSegment(
                        timestamp: priorStart,
                        endTimestamp: priorEnd,
                        text: replacedText,
                        languageCode: lang,
                        kind: .speech
                    )
                ]
            }
            return
        }

        if !metrics.committedDeltaWords.isEmpty {
            let built = TinyASRFormatter.buildTimedSegments(
                from: metrics.committedDeltaWords,
                languageCode: lang,
                audioOffset: sessionAudioOffsetSeconds,
                leadSilenceSeconds: leadSilenceSeconds,
                syntheticSilenceCheckpoints: syntheticSilenceCheckpoints
            )
            if !built.isEmpty {
                currentSessionSegments.append(contentsOf: built)
                return
            }
        }

        let deltaText = TinyASRFormatter.format(pieces: metrics.committedDeltaPieces, languageCode: lang)
        guard !deltaText.isEmpty else { return }
        let ts = resolvedAudioTimestamp(wordStart: metrics.commitStartTime)
        let endTS = metrics.latestCommittedEndTime.map { resolvedAudioTimestamp(wordStart: $0) }
        currentSessionSegments.append(MeetingSegment(timestamp: ts, endTimestamp: endTS, text: deltaText, languageCode: lang, kind: .speech))
    }

    private func resolvedAudioTimestamp(wordStart: Double?) -> Double {
        if let wordStart {
            var subtract = leadSilenceSeconds
            for cp in syntheticSilenceCheckpoints where wordStart >= cp.decoderTime {
                subtract = cp.cumulativeSilence
            }
            return max(0, sessionAudioOffsetSeconds + max(0, wordStart - subtract))
        }
        let pushedSec = Double(currentSessionSamplesPushed) / 16_000.0
        return max(0, sessionAudioOffsetSeconds + max(0, pushedSec - 1.0))
    }

    func finishLiveSession(
        allCapturedSamples: [Float],
        language: DictationLanguage,
        autoFallbackCode: String = "fr",
        contextText: String? = nil,
        vocabulary: [String] = []
    ) throws -> TinyASRResult {
        let started = CFAbsoluteTimeGetCurrent()

        if let initialLang = liveLanguageCode, liveSession != nil {
            // In multilingual mode, verify the final uncommitted turn before finalizing in case
            // the meeting ended right after a phrase in a different language.
            if liveContinuousSwitching && turnHadSpeech && activeTurnSamples.count >= 16_000 {
                let nowSec = Double(totalAudioSamplesReceived) / 16_000.0
                _ = try? probeAndSwitchIfNeeded(
                    currentLang: initialLang,
                    atTurnBoundary: true,
                    currentAudioSeconds: nowSec
                )
            }

            // Re-read the active session pointer safely (never fall back to a freed C pointer).
            if let activeSession = liveSession, let activeLang = liveLanguageCode {
                let tailSilence = [Float](repeating: 0, count: 9600) // 0.6 s trailing silence
                tailSilence.withUnsafeBufferPointer { buf in
                    if let raw = tinyasr_session_push(activeSession, buf.baseAddress, buf.count) {
                        let metrics = TinyASRFormatter.applySessionEventsTimed(
                            String(cString: raw),
                            committed: &liveCommitted,
                            open: &liveOpen,
                            tail: &liveTail
                        )
                        if metrics.didRefineCommit {
                            recordCanonicalCommit(metrics: metrics, lang: activeLang)
                        }
                    }
                }
                if let raw = tinyasr_session_finish(activeSession) {
                    let metrics = TinyASRFormatter.applySessionEventsTimed(
                        String(cString: raw),
                        committed: &liveCommitted,
                        open: &liveOpen,
                        tail: &liveTail
                    )
                    if metrics.didRefineCommit {
                        recordCanonicalCommit(metrics: metrics, lang: activeLang)
                    }
                }

                // Include any residual partial tail if finish didn't emit a commit for it.
                let residualPartial = TinyASRFormatter.format(pieces: liveOpen + liveTail, languageCode: activeLang)
                if !residualPartial.isEmpty && !(currentSessionSegments.last?.text.contains(residualPartial) ?? false) {
                    let ts = resolvedAudioTimestamp(wordStart: nil)
                    currentSessionSegments.append(MeetingSegment(timestamp: ts, text: residualPartial, languageCode: activeLang))
                }

                let allSegments = archivedSegments + currentSessionSegments
                let finalLive = allSegments
                    .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n\n")
                resetLiveState()

                if !finalLive.isEmpty {
                    return TinyASRResult(
                        text: finalLive,
                        resolvedLanguage: activeLang,
                        detectedConfidence: nil,
                        processingSeconds: CFAbsoluteTimeGetCurrent() - started,
                        segments: allSegments
                    )
                }
            } else {
                resetLiveState()
            }
        } else {
            resetLiveState()
        }

        // Fallback for very short clips (< 1.2 s in Auto mode) or empty live tail: full-context pass.
        guard !allCapturedSamples.isEmpty else {
            return TinyASRResult(
                text: "",
                resolvedLanguage: language == .auto ? autoFallbackCode : language.rawValue,
                detectedConfidence: nil,
                processingSeconds: CFAbsoluteTimeGetCurrent() - started,
                segments: []
            )
        }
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

    private func makeLiveSnapshot(
        lang: String,
        didRefineCommit: Bool,
        didSwitchLanguage: Bool = false
    ) -> LiveTranscriptUpdate {
        let sessionCommitted = TinyASRFormatter.format(pieces: liveCommitted, languageCode: lang)
        let partialText = TinyASRFormatter.format(pieces: liveOpen + liveTail, languageCode: lang)

        var newDelta: String? = nil
        if didRefineCommit && !sessionCommitted.isEmpty && sessionCommitted != lastEmittedCommittedSnapshot {
            if !lastEmittedCommittedSnapshot.isEmpty && sessionCommitted.hasPrefix(lastEmittedCommittedSnapshot) {
                let tail = String(sessionCommitted.dropFirst(lastEmittedCommittedSnapshot.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty { newDelta = tail }
            } else {
                newDelta = sessionCommitted
            }
            lastEmittedCommittedSnapshot = sessionCommitted
        }

        let canonical = archivedSegments + currentSessionSegments
        let fullCommitted = canonical
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")

        return LiveTranscriptUpdate(
            committedText: fullCommitted,
            partialText: partialText,
            resolvedLanguage: lang,
            didRefineCommit: didRefineCommit,
            newCommittedDelta: newDelta,
            didSwitchLanguage: didSwitchLanguage,
            canonicalSegments: canonical
        )
    }

    private func hasSpeechEnergy(_ samples: [Float]) -> Bool {
        guard !samples.isEmpty else { return false }
        var sum: Float = 0
        for s in samples { sum += s * s }
        let rms = sqrt(sum / Float(samples.count))
        // Low pre-filter (-54 dBFS) so distant speakers still reach Silero VAD inside TinyLID.
        return rms > 0.002
    }

    /// Transcribes any `AVAudioFile`-readable audio file (`.m4a`, `.wav`, `.mp3`, `.caf`, `.aiff`) at
    /// arbitrary sample rate and channel count using bounded-RAM streaming resampling to 16 kHz mono.
    /// Produces granular timed segments (`timestamp` + `endTimestamp`), supports progress reporting,
    /// honors cooperative `Task` cancellation between chunks, and applies custom vocabulary biasing.
    func transcribeAudioFile(
        at url: URL,
        language: DictationLanguage,
        candidateCodes: [String] = ["fr", "en"],
        autoFallbackCode: String = "fr",
        contextText: String? = nil,
        vocabulary: [String] = [],
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> TinyASRResult {
        try Task.checkCancellation()
        let started = CFAbsoluteTimeGetCurrent()
        let totalDuration = AudioStorage.probeAudioDuration(at: url) ?? 0

        let resolvedCode: String
        let confidence: Float?
        if language == .auto {
            var probeSamples: [Float] = []
            probeSamples.reserveCapacity(160_000)
            try AudioStorage.stream16kMonoChunks(from: url, chunkFrames: 32_000, maxTotalFrames: 400_000) { chunk in
                try Task.checkCancellation()
                probeSamples.append(contentsOf: chunk)
            }
            try Task.checkCancellation()
            guard !probeSamples.isEmpty else { throw TinyASRError.emptyAudio }
            let candidatesCSV = Self.normalizeCandidates(candidateCodes, fallback: autoFallbackCode).joined(separator: ",")
            let detected = try detectLanguage(samples: probeSamples, candidates: candidatesCSV, fallback: autoFallbackCode)
            resolvedCode = detected.code
            confidence = detected.confidence
        } else {
            resolvedCode = language.rawValue
            confidence = nil
        }

        try Task.checkCancellation()
        let packName = DictationLanguage.modelPack(forResolvedCode: resolvedCode)
        let model = try ensurePackLoaded(packName)

        var err = [CChar](repeating: 0, count: 512)
        guard let fileDecoder = tinyasr_file_new(model, resolvedCode, fileBeam, &err, err.count) else {
            throw TinyASRError.decodeFailed(String(cString: err))
        }
        defer { tinyasr_file_free(fileDecoder) }

        let vocabArg = vocabulary.isEmpty ? nil : vocabulary.joined(separator: "\n")
        let trimmedContext = contextText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let ctxArg = (trimmedContext?.isEmpty ?? true) ? nil : String(trimmedContext!.suffix(500))
        if vocabArg != nil || ctxArg != nil {
            tinyasr_file_set_context(fileDecoder, vocabArg, ctxArg, nil, 0)
        }

        var allPieces: [String] = []
        var allTimedWords: [TimedASRWord] = []
        let leadOffset: Double = 0.3

        func drainChunks() {
            while let rawJSON = tinyasr_file_next(fileDecoder) {
                let s = String(cString: rawJSON)
                guard let data = s.data(using: .utf8),
                      let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                      !arr.isEmpty else {
                    continue
                }
                TinyASRFormatter.appendWordObjects(arr, into: &allPieces)
                allTimedWords.append(contentsOf: TinyASRFormatter.parseWordObjects(arr))
            }
        }

        let lead = [Float](repeating: 0, count: 4800) // 0.3 s
        lead.withUnsafeBufferPointer { buf in
            tinyasr_file_push(fileDecoder, buf.baseAddress, buf.count)
        }

        var pushedAny = false
        var pushedSamples: Int64 = 0
        try AudioStorage.stream16kMonoChunks(from: url, chunkFrames: 80_000) { chunk in
            try Task.checkCancellation()
            guard !chunk.isEmpty, let base = chunk.baseAddress else { return }
            pushedAny = true
            pushedSamples += Int64(chunk.count)
            tinyasr_file_push(fileDecoder, base, chunk.count)
            drainChunks()
            if let onProgress, totalDuration > 0 {
                let frac = min(0.95, (Double(pushedSamples) / 16_000.0) / totalDuration)
                onProgress(frac)
            }
        }

        try Task.checkCancellation()
        guard pushedAny else { throw TinyASRError.emptyAudio }

        let tail = [Float](repeating: 0, count: 9600) // 0.6 s
        tail.withUnsafeBufferPointer { buf in
            tinyasr_file_push(fileDecoder, buf.baseAddress, buf.count)
        }
        tinyasr_file_finish(fileDecoder)
        drainChunks()

        // Build timed segments across the entire word stream so `join: true` tokens straddling decoder chunks never split mid-word.
        let segments = TinyASRFormatter.buildTimedSegments(
            from: allTimedWords,
            languageCode: resolvedCode,
            audioOffset: 0,
            leadSilenceSeconds: leadOffset
        )
        onProgress?(1.0)

        let joined = segments.isEmpty
            ? TinyASRFormatter.format(pieces: allPieces, languageCode: resolvedCode)
            : segments.map(\.text).joined(separator: "\n\n")
        return TinyASRResult(
            text: joined,
            resolvedLanguage: resolvedCode,
            detectedConfidence: confidence,
            processingSeconds: CFAbsoluteTimeGetCurrent() - started,
            segments: segments,
            timedWords: allTimedWords
        )
    }

    // MARK: - Full-context Chunked File Transcription (~2-3 MiB RAM even for hour-long meetings)

    func transcribeCAFSegments(
        cafURLs: [URL],
        language: DictationLanguage,
        candidateCodes: [String] = ["fr", "en"],
        autoFallbackCode: String = "fr",
        contextText: String? = nil,
        vocabulary: [String] = []
    ) throws -> TinyASRResult {
        guard !cafURLs.isEmpty else { throw TinyASRError.emptyAudio }
        let started = CFAbsoluteTimeGetCurrent()

        let resolvedCode: String
        let confidence: Float?
        if language == .auto {
            // Probe first readable speech excerpt (~25 s max) for language detection.
            let probeSamples = Self.readLeadingSamples16kMono(from: cafURLs, maxSamples: 400_000)
            let candidatesCSV = Self.normalizeCandidates(candidateCodes, fallback: autoFallbackCode).joined(separator: ",")
            let detected = try detectLanguage(samples: probeSamples, candidates: candidatesCSV, fallback: autoFallbackCode)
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

        let vocabArg = vocabulary.isEmpty ? nil : vocabulary.joined(separator: "\n")
        let trimmedContext = contextText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let ctxArg = (trimmedContext?.isEmpty ?? true) ? nil : String(trimmedContext!.suffix(500))
        if vocabArg != nil || ctxArg != nil {
            tinyasr_file_set_context(fileDecoder, vocabArg, ctxArg, nil, 0)
        }

        var allPieces: [String] = []
        var allTimedWords: [TimedASRWord] = []

        func drainChunks() {
            while let rawJSON = tinyasr_file_next(fileDecoder) {
                let s = String(cString: rawJSON)
                guard let data = s.data(using: .utf8),
                      let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                      !arr.isEmpty else {
                    continue
                }
                TinyASRFormatter.appendWordObjects(arr, into: &allPieces)
                allTimedWords.append(contentsOf: TinyASRFormatter.parseWordObjects(arr))
            }
        }

        let lead = [Float](repeating: 0, count: 4800) // 0.3 s
        lead.withUnsafeBufferPointer { buf in
            tinyasr_file_push(fileDecoder, buf.baseAddress, buf.count)
        }

        let chunkSize: AVAudioFrameCount = 80_000 // 5.0 s at 16 kHz -> ~320 KB buffer
        var pushedAny = false
        for url in cafURLs {
            guard let reader = try? AVAudioFile(forReading: url),
                  let buffer = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: chunkSize) else {
                continue
            }
            while reader.framePosition < reader.length {
                buffer.frameLength = 0
                do {
                    try reader.read(into: buffer, frameCount: chunkSize)
                } catch {
                    break // Recover readable prefix on truncated crash CAF
                }
                guard buffer.frameLength > 0, let ch = buffer.floatChannelData?[0] else { break }
                pushedAny = true
                tinyasr_file_push(fileDecoder, ch, Int(buffer.frameLength))
                drainChunks()
            }
        }

        guard pushedAny else { throw TinyASRError.emptyAudio }

        let tail = [Float](repeating: 0, count: 9600) // 0.6 s
        tail.withUnsafeBufferPointer { buf in
            tinyasr_file_push(fileDecoder, buf.baseAddress, buf.count)
        }
        tinyasr_file_finish(fileDecoder)
        drainChunks()

        let segments = TinyASRFormatter.buildTimedSegments(
            from: allTimedWords,
            languageCode: resolvedCode,
            audioOffset: 0,
            leadSilenceSeconds: 0.3
        )
        let joined = segments.isEmpty
            ? TinyASRFormatter.format(pieces: allPieces, languageCode: resolvedCode)
            : segments.map(\.text).joined(separator: "\n\n")
        return TinyASRResult(
            text: joined,
            resolvedLanguage: resolvedCode,
            detectedConfidence: confidence,
            processingSeconds: CFAbsoluteTimeGetCurrent() - started,
            segments: segments,
            timedWords: allTimedWords
        )
    }

    private static func readLeadingSamples16kMono(from urls: [URL], maxSamples: Int) -> [Float] {
        var collected: [Float] = []
        collected.reserveCapacity(min(maxSamples, 160_000))
        let blockFrames: AVAudioFrameCount = 32_000
        for url in urls {
            guard collected.count < maxSamples,
                  let reader = try? AVAudioFile(forReading: url),
                  let buffer = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: blockFrames) else {
                continue
            }
            while reader.framePosition < reader.length && collected.count < maxSamples {
                buffer.frameLength = 0
                guard (try? reader.read(into: buffer, frameCount: blockFrames)) != nil,
                      buffer.frameLength > 0,
                      let ch = buffer.floatChannelData?[0] else { break }
                let needed = min(Int(buffer.frameLength), maxSamples - collected.count)
                collected.append(contentsOf: UnsafeBufferPointer(start: ch, count: needed))
            }
        }
        return collected
    }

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

        let vocabArg = vocabulary.isEmpty ? nil : vocabulary.joined(separator: "\n")
        let trimmedContext = contextText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let ctxArg = (trimmedContext?.isEmpty ?? true) ? nil : String(trimmedContext!.suffix(500))
        if vocabArg != nil || ctxArg != nil {
            tinyasr_file_set_context(fileDecoder, vocabArg, ctxArg, nil, 0)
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
            processingSeconds: elapsed,
            segments: joined.isEmpty ? [] : [MeetingSegment(timestamp: 0, text: joined, languageCode: resolvedCode)]
        )
    }
}
