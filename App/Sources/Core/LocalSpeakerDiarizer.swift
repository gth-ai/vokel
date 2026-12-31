import Accelerate
import AVFoundation
import CoreML
import Foundation

enum LocalDiarizerError: LocalizedError, Equatable {
    case missingModels
    case audioTooShort
    case noSpeechDetected
    case inferenceFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingModels:
            return L10n.tr("diarization.error.missing_models")
        case .audioTooShort:
            return L10n.tr("diarization.error.audio_too_short")
        case .noSpeechDetected:
            return L10n.tr("diarization.error.no_speech")
        case .inferenceFailed(let detail):
            return L10n.tr("diarization.error.failed", detail)
        }
    }
}

struct DiarizedTurn: Equatable, Sendable {
    let speakerID: String
    let start: TimeInterval
    let end: TimeInterval
}

struct DiarizationResult: Equatable, Sendable {
    let profiles: [MeetingSpeakerProfile]
    let turns: [DiarizedTurn]
}

/// 100% on-device neural speaker diarizer powered by Apple CoreML / Neural Engine:
/// - `pyannote_segmentation.mlmodelc` (PyAnnote Segmentation 3.0, MIT) for 10 s window powerset VAD/turn masks
/// - `wespeaker_int8.mlmodelc` (WeSpeaker VoxCeleb ResNet34-LM INT8, CC-BY-4.0) for 256-dim speaker embeddings
/// - Cached-similarity O(n^2) weighted-centroid Agglomerative Hierarchical Clustering (AHC),
///   nearest-centroid assignment for brief utterances, and turn smoothing.
/// Runs in bounded streaming memory (~5–25 MB peak working buffers even for multi-hour meetings).
actor LocalSpeakerDiarizer {
    static let shared = LocalSpeakerDiarizer()

    private static let sampleRate: Double = 16_000.0
    private static let windowSamples = 160_000 // 10.0 s
    private static let segmentationFrames = 589
    private static let powersetClassCount = 7
    private static let localSpeakerSlots = 3
    private static let frameDurationSeconds: Double = 10.0 / 589.0
    private static let embeddingDim = 256
    private static let minSoloFramesForClustering = 45 // ~0.76 s clean solo speech for AHC anchor
    private static let minSoloFramesForBrief = 18      // ~0.31 s short turn reassigned to nearest centroid
    private static let maxPreviewClipSeconds: Double = 5.0
    private static let powerset: [[Int]] = [
        [],
        [0],
        [1],
        [2],
        [0, 1],
        [0, 2],
        [1, 2]
    ]

    private let modelsDirectory: URL
    private var segmentationModel: MLModel?
    private var embeddingModel: MLModel?

    init(modelsDirectory: URL? = nil) {
        if let modelsDirectory {
            self.modelsDirectory = modelsDirectory
        } else if let bundled = Bundle.main.url(forResource: "models", withExtension: nil) {
            self.modelsDirectory = bundled
        } else {
            self.modelsDirectory = Bundle.main.bundleURL.appendingPathComponent("models", isDirectory: true)
        }
    }

    nonisolated var modelsAvailable: Bool {
        let fm = FileManager.default
        let seg = modelsDirectory.appendingPathComponent("pyannote_segmentation.mlmodelc")
        let emb = modelsDirectory.appendingPathComponent("wespeaker_int8.mlmodelc")
        return fm.fileExists(atPath: seg.path) && fm.fileExists(atPath: emb.path)
    }

    /// Releases loaded CoreML models to keep steady-state app RAM low between diarization runs.
    func unloadModels() {
        segmentationModel = nil
        embeddingModel = nil
    }

    private func ensureModelsLoaded() throws -> (segmentation: MLModel, embedding: MLModel) {
        if let s = segmentationModel, let e = embeddingModel {
            return (s, e)
        }
        let segURL = modelsDirectory.appendingPathComponent("pyannote_segmentation.mlmodelc")
        let embURL = modelsDirectory.appendingPathComponent("wespeaker_int8.mlmodelc")
        let fm = FileManager.default
        guard fm.fileExists(atPath: segURL.path), fm.fileExists(atPath: embURL.path) else {
            throw LocalDiarizerError.missingModels
        }
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .all
        do {
            let s = try MLModel(contentsOf: segURL, configuration: cfg)
            let e = try MLModel(contentsOf: embURL, configuration: cfg)
            segmentationModel = s
            embeddingModel = e
            return (s, e)
        } catch {
            throw LocalDiarizerError.inferenceFailed(error.localizedDescription)
        }
    }

    /// Diarizes any `AVAudioFile`-readable recording (`.m4a`, `.wav`, `.mp3`, `.caf`, etc.) on-device.
    /// - Parameters:
    ///   - audioURL: Path to the local audio file.
    ///   - expectedSpeakerCount: Optional soft hint for expected speaker count (only nudges merges above similarity floor).
    ///   - cosineThreshold: Maximum cosine **distance** (`1 - cosineSimilarity`, default `0.58` -> min similarity `0.42`).
    ///   - onProgress: Optional Sendable progress callback (`0.0 ... 1.0`).
    /// Honors cooperative `Task` cancellation between 10-second windows and throughout AHC clustering.
    func diarize(
        audioURL: URL,
        expectedSpeakerCount: Int? = nil,
        cosineThreshold: Float = 0.58,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> DiarizationResult {
        try Task.checkCancellation()
        guard let totalDuration = AudioStorage.probeAudioDuration(at: audioURL), totalDuration >= 1.5 else {
            throw LocalDiarizerError.audioTooShort
        }

        let (segModel, embModel) = try ensureModelsLoaded()
        defer { unloadModels() }

        let audioArray = try MLMultiArray(shape: [1, 1, NSNumber(value: Self.windowSamples)], dataType: .float32)
        let wavArray = try MLMultiArray(shape: [NSNumber(value: Self.localSpeakerSlots), NSNumber(value: Self.windowSamples)], dataType: .float32)
        let maskArray = try MLMultiArray(shape: [NSNumber(value: Self.localSpeakerSlots), NSNumber(value: Self.segmentationFrames)], dataType: .float32)

        struct WindowObservation {
            let windowStart: Double
            let frameRanges: [(startFrame: Int, endFrame: Int)]
            let soloRanges: [(startFrame: Int, endFrame: Int)]
            let soloFrames: Int
            let embedding: [Float]
        }

        var reliableObservations: [WindowObservation] = []
        var briefObservations: [WindowObservation] = []
        var sampleBuffer: [Float] = []
        sampleBuffer.reserveCapacity(Self.windowSamples + 32_000)
        var currentWindowStartSeconds: Double = 0

        func processWindow(_ samples: [Float], windowStart: Double) throws {
            try Task.checkCancellation()
            guard samples.count >= 8_000 else { return }

            let copyCount = min(samples.count, Self.windowSamples)
            try Self.fillFloat32ArrayRow(samples, count: copyCount, into: audioArray, row: 0, cols: Self.windowSamples)

            let segProvider = try MLDictionaryFeatureProvider(dictionary: [
                "audio": MLFeatureValue(multiArray: audioArray)
            ])
            let segOutput = try segModel.prediction(from: segProvider)
            guard let segMulti = segOutput.featureValue(for: "segments")?.multiArrayValue else {
                throw LocalDiarizerError.inferenceFailed("Missing segmentation output")
            }

            let segMatrix = try Self.readFloatMatrix(
                segMulti,
                expectedRows: Self.segmentationFrames,
                expectedCols: Self.powersetClassCount
            )
            let validFrames = min(
                Self.segmentationFrames,
                max(1, Int((Double(copyCount) / Double(Self.windowSamples)) * Double(Self.segmentationFrames)))
            )

            var masks = Array(repeating: [Float](repeating: 0, count: Self.segmentationFrames), count: Self.localSpeakerSlots)
            var soloCounts = Array(repeating: 0, count: Self.localSpeakerSlots)
            var activeRanges: [[(Int, Int)]] = Array(repeating: [], count: Self.localSpeakerSlots)
            var soloRanges: [[(Int, Int)]] = Array(repeating: [], count: Self.localSpeakerSlots)
            var activeOpen: [Int?] = Array(repeating: nil, count: Self.localSpeakerSlots)
            var soloOpen: [Int?] = Array(repeating: nil, count: Self.localSpeakerSlots)

            for f in 0..<validFrames {
                let rowOffset = f * Self.powersetClassCount
                var bestClass = 0
                var bestVal = segMatrix[rowOffset]
                for c in 1..<Self.powersetClassCount {
                    let v = segMatrix[rowOffset + c]
                    if v > bestVal {
                        bestVal = v
                        bestClass = c
                    }
                }
                let active = Self.powerset[bestClass]
                for slot in 0..<Self.localSpeakerSlots {
                    let isSolo = (active.count == 1 && active[0] == slot)
                    let isPresent = active.contains(slot)
                    if isSolo {
                        masks[slot][f] = 1.0
                        soloCounts[slot] += 1
                        if soloOpen[slot] == nil { soloOpen[slot] = f }
                    } else if let openSolo = soloOpen[slot] {
                        soloRanges[slot].append((openSolo, f))
                        soloOpen[slot] = nil
                    }
                    if isPresent {
                        if activeOpen[slot] == nil { activeOpen[slot] = f }
                    } else if let openStart = activeOpen[slot] {
                        activeRanges[slot].append((openStart, f))
                        activeOpen[slot] = nil
                    }
                }
            }
            for slot in 0..<Self.localSpeakerSlots {
                if let openStart = activeOpen[slot] {
                    activeRanges[slot].append((openStart, validFrames))
                }
                if let openSolo = soloOpen[slot] {
                    soloRanges[slot].append((openSolo, validFrames))
                }
            }

            let candidateSlots = (0..<Self.localSpeakerSlots).filter { soloCounts[$0] >= Self.minSoloFramesForBrief }
            guard !candidateSlots.isEmpty else { return }

            // CRITICAL: `wespeaker_int8.mlmodelc` reads `waveform[0]` and broadcasts its FBank features
            // across all 3 mask rows. Populate row 0 unconditionally (and rows 1..2 for full compatibility)
            // even when only local slot 1 or 2 is active.
            try Self.prepareWeSpeakerInputs(
                samples: samples,
                sampleCount: copyCount,
                masks: masks,
                activeSlots: candidateSlots,
                wavArray: wavArray,
                maskArray: maskArray
            )

            let embProvider = try MLDictionaryFeatureProvider(dictionary: [
                "waveform": MLFeatureValue(multiArray: wavArray),
                "mask": MLFeatureValue(multiArray: maskArray)
            ])
            let embOutput = try embModel.prediction(from: embProvider)
            guard let embMulti = embOutput.featureValue(for: "embedding")?.multiArrayValue else {
                throw LocalDiarizerError.inferenceFailed("Missing embedding output")
            }
            let embMatrix = try Self.readFloatMatrix(
                embMulti,
                expectedRows: Self.localSpeakerSlots,
                expectedCols: Self.embeddingDim
            )

            for slot in candidateSlots {
                let startOffset = slot * Self.embeddingDim
                let rawVec = Array(embMatrix[startOffset..<(startOffset + Self.embeddingDim)])
                let normalized = Self.l2Normalized(rawVec)
                let obs = WindowObservation(
                    windowStart: windowStart,
                    frameRanges: activeRanges[slot],
                    soloRanges: soloRanges[slot],
                    soloFrames: soloCounts[slot],
                    embedding: normalized
                )
                if soloCounts[slot] >= Self.minSoloFramesForClustering {
                    reliableObservations.append(obs)
                } else {
                    briefObservations.append(obs)
                }
            }
        }

        // Stream 16 kHz mono audio in 10-second windows with flat RAM footprint.
        try AudioStorage.stream16kMonoChunks(from: audioURL, chunkFrames: 32_000) { chunk in
            try Task.checkCancellation()
            sampleBuffer.append(contentsOf: chunk)
            while sampleBuffer.count >= Self.windowSamples {
                let window = Array(sampleBuffer.prefix(Self.windowSamples))
                sampleBuffer.removeFirst(Self.windowSamples)
                try autoreleasepool {
                    try processWindow(window, windowStart: currentWindowStartSeconds)
                }
                currentWindowStartSeconds += Double(Self.windowSamples) / Self.sampleRate
                if let onProgress, totalDuration > 0 {
                    onProgress(min(0.90, (currentWindowStartSeconds / totalDuration) * 0.90))
                }
            }
        }

        if sampleBuffer.count >= 8_000 {
            try autoreleasepool {
                try processWindow(sampleBuffer, windowStart: currentWindowStartSeconds)
            }
        }

        try Task.checkCancellation()
        // If only brief utterances existed in a very short clip, promote them so short audio still succeeds.
        if reliableObservations.isEmpty && !briefObservations.isEmpty {
            reliableObservations = briefObservations
            briefObservations = []
        }
        guard !reliableObservations.isEmpty else {
            throw LocalDiarizerError.noSpeechDetected
        }

        let weights = reliableObservations.map { Float($0.soloFrames) }
        let embeddings = reliableObservations.map(\.embedding)
        let assignments = try Self.clusterEmbeddings(
            embeddings: embeddings,
            weights: weights,
            cosineThreshold: cosineThreshold,
            expectedSpeakerCount: expectedSpeakerCount,
            frameDurationSeconds: Self.frameDurationSeconds
        )

        onProgress?(0.96)

        var rawTurns: [DiarizedTurn] = []
        var speakerFrameTotals: [String: Int] = [:]
        var bestSamplePerSpeaker: [String: (score: Float, start: Double, end: Double)] = [:]
        var fallbackSoloPerSpeaker: [String: (duration: Double, start: Double, end: Double)] = [:]

        func recordObservation(_ obs: WindowObservation, spkIdx: Int, allowSampleSelection: Bool) {
            let speakerID = "S\(spkIdx + 1)"
            speakerFrameTotals[speakerID, default: 0] += obs.soloFrames

            if allowSampleSelection,
               let longestSolo = obs.soloRanges.max(by: { ($0.endFrame - $0.startFrame) < ($1.endFrame - $1.startFrame) }) {
                let soloRunFrames = max(0, longestSolo.endFrame - longestSolo.startFrame)
                let soloRunSec = Double(soloRunFrames) * Self.frameDurationSeconds
                let clipStart = obs.windowStart + Double(longestSolo.startFrame) * Self.frameDurationSeconds
                let soloEnd = obs.windowStart + Double(longestSolo.endFrame) * Self.frameDurationSeconds
                let clipEnd = min(totalDuration, soloEnd, clipStart + Self.maxPreviewClipSeconds)
                if soloRunSec >= 0.75, clipEnd > clipStart + 0.4 {
                    let centroid = assignments.centroids[spkIdx]
                    let sim = Self.cosineSimilarity(obs.embedding, centroid)
                    let durationFactor = Float(min(1.0, soloRunSec / 4.5))
                    let sampleScore = sim * durationFactor
                    if sampleScore > (bestSamplePerSpeaker[speakerID]?.score ?? -1.0) {
                        bestSamplePerSpeaker[speakerID] = (sampleScore, clipStart, clipEnd)
                    }
                } else if soloRunSec > (fallbackSoloPerSpeaker[speakerID]?.duration ?? 0), clipEnd > clipStart + 0.2 {
                    fallbackSoloPerSpeaker[speakerID] = (soloRunSec, clipStart, clipEnd)
                }
            }

            for (fStart, fEnd) in obs.frameRanges {
                let tStart = obs.windowStart + Double(fStart) * Self.frameDurationSeconds
                let tEnd = min(totalDuration, obs.windowStart + Double(fEnd) * Self.frameDurationSeconds)
                if tEnd - tStart >= 0.25 {
                    rawTurns.append(DiarizedTurn(speakerID: speakerID, start: tStart, end: tEnd))
                }
            }
        }

        for (idx, obs) in reliableObservations.enumerated() {
            guard let spkIdx = assignments.speakerIndices[idx] else { continue }
            recordObservation(obs, spkIdx: spkIdx, allowSampleSelection: true)
        }

        // Reassign brief utterances (0.3–0.75 s) using established speaker centroids so short responders remain tracked.
        for obs in briefObservations {
            try Task.checkCancellation()
            var bestIdx = -1
            var bestSim: Float = -2.0
            for (rank, centroid) in assignments.centroids.enumerated() {
                let sim = Self.cosineSimilarity(obs.embedding, centroid)
                if sim > bestSim {
                    bestSim = sim
                    bestIdx = rank
                }
            }
            if bestIdx >= 0 && bestSim >= 0.35 {
                recordObservation(obs, spkIdx: bestIdx, allowSampleSelection: false)
            }
        }

        let smoothedTurns = Self.smoothTurns(rawTurns)
        var turnCounts: [String: Int] = [:]
        var speakingTotals: [String: Double] = [:]
        for turn in smoothedTurns {
            turnCounts[turn.speakerID, default: 0] += 1
            speakingTotals[turn.speakerID, default: 0] += max(0, turn.end - turn.start)
        }

        let profiles: [MeetingSpeakerProfile] = (0..<assignments.centroids.count).compactMap { idx -> MeetingSpeakerProfile? in
            let spkID = "S\(idx + 1)"
            let spoken = speakingTotals[spkID] ?? (Double(speakerFrameTotals[spkID] ?? 0) * Self.frameDurationSeconds)
            guard spoken > 0 else { return nil }
            let clip: (score: Float, start: Double, end: Double)
            if let best = bestSamplePerSpeaker[spkID] {
                clip = best
            } else if let soloFallback = fallbackSoloPerSpeaker[spkID] {
                clip = (0, soloFallback.start, soloFallback.end)
            } else if let firstTurn = smoothedTurns.first(where: { $0.speakerID == spkID }) {
                clip = (0, firstTurn.start, min(totalDuration, firstTurn.end, firstTurn.start + Self.maxPreviewClipSeconds))
            } else {
                clip = (0, 0, min(Self.maxPreviewClipSeconds, totalDuration))
            }
            return MeetingSpeakerProfile(
                id: spkID,
                displayName: nil,
                speakingSeconds: spoken,
                sampleStartSeconds: clip.start,
                sampleEndSeconds: clip.end,
                turnCount: turnCounts[spkID] ?? 1
            )
        }

        onProgress?(1.0)
        return DiarizationResult(profiles: profiles, turns: smoothedTurns)
    }

    // MARK: - Safe CoreML MLMultiArray I/O (strided & type-validated)

    /// Prepares the WeSpeaker `(3, 160000)` waveform and `(3, 589)` mask arrays.
    /// Always populates `waveform[0]` (as well as rows `1` and `2`) because `wespeaker_int8.mlmodelc`
    /// extracts FBank features exclusively from row `0` and broadcasts them across all 3 masks.
    static func prepareWeSpeakerInputs(
        samples: [Float],
        sampleCount: Int,
        masks: [[Float]],
        activeSlots: [Int],
        wavArray: MLMultiArray,
        maskArray: MLMultiArray
    ) throws {
        guard wavArray.dataType == .float32, maskArray.dataType == .float32 else {
            throw LocalDiarizerError.inferenceFailed("Unexpected CoreML input buffer dataType")
        }
        guard wavArray.shape.count == 2,
              wavArray.shape[0].intValue == localSpeakerSlots,
              wavArray.shape[1].intValue == windowSamples,
              maskArray.shape.count == 2,
              maskArray.shape[0].intValue == localSpeakerSlots,
              maskArray.shape[1].intValue == segmentationFrames else {
            throw LocalDiarizerError.inferenceFailed("Unexpected CoreML input shape")
        }

        let copyCount = min(sampleCount, min(samples.count, windowSamples))
        for row in 0..<localSpeakerSlots {
            try fillFloat32ArrayRow(samples, count: copyCount, into: wavArray, row: row, cols: windowSamples)
        }

        let zeroMask = [Float](repeating: 0, count: segmentationFrames)
        let activeSet = Set(activeSlots)
        for slot in 0..<localSpeakerSlots {
            if activeSet.contains(slot), slot < masks.count {
                try fillFloat32ArrayRow(masks[slot], count: min(masks[slot].count, segmentationFrames), into: maskArray, row: slot, cols: segmentationFrames)
            } else {
                try fillFloat32ArrayRow(zeroMask, count: segmentationFrames, into: maskArray, row: slot, cols: segmentationFrames)
            }
        }
    }

    static func fillFloat32ArrayRow(
        _ source: [Float],
        count: Int,
        into array: MLMultiArray,
        row: Int,
        cols: Int
    ) throws {
        guard array.dataType == .float32 else {
            throw LocalDiarizerError.inferenceFailed("Expected Float32 MLMultiArray")
        }
        let rank = array.shape.count
        guard rank >= 2 else {
            throw LocalDiarizerError.inferenceFailed("Invalid MLMultiArray rank \(rank)")
        }
        let lastDim = array.shape[rank - 1].intValue
        let rowDim = array.shape[rank - 2].intValue
        guard row >= 0, row < rowDim, lastDim == cols else {
            throw LocalDiarizerError.inferenceFailed("MLMultiArray row/col mismatch")
        }
        let rowStride = array.strides[rank - 2].intValue
        let colStride = array.strides[rank - 1].intValue
        let copyCount = max(0, min(count, min(source.count, cols)))

        array.withUnsafeMutableBytes { rawBuf, _ in
            let ptr = rawBuf.bindMemory(to: Float.self)
            guard let base = ptr.baseAddress else { return }
            let rowStart = row * rowStride
            guard rowStart + (cols - 1) * colStride < ptr.count else { return }
            if colStride == 1 {
                memset(base.advanced(by: rowStart), 0, cols * MemoryLayout<Float>.size)
                if copyCount > 0 {
                    source.withUnsafeBufferPointer { src in
                        if let srcBase = src.baseAddress {
                            _ = memcpy(base.advanced(by: rowStart), srcBase, copyCount * MemoryLayout<Float>.size)
                        }
                    }
                }
            } else {
                for c in 0..<cols {
                    base[rowStart + c * colStride] = c < copyCount ? source[c] : 0
                }
            }
        }
    }

    /// Reads a 2D (or `[1, rows, cols]` 3D) CoreML `MLMultiArray` safely using actual `dataType`, `shape`,
    /// and `strides`, supporting `.float32`, `.float16`, and `.double` without assuming contiguous layout.
    static func readFloatMatrix(
        _ multi: MLMultiArray,
        expectedRows: Int,
        expectedCols: Int
    ) throws -> [Float] {
        let dims = multi.shape.map(\.intValue)
        let strides = multi.strides.map(\.intValue)

        let rowStride: Int
        let colStride: Int
        if dims.count == 2 && dims[0] == expectedRows && dims[1] == expectedCols {
            rowStride = strides[0]
            colStride = strides[1]
        } else if dims.count == 3 && dims[0] == 1 && dims[1] == expectedRows && dims[2] == expectedCols {
            rowStride = strides[1]
            colStride = strides[2]
        } else {
            throw LocalDiarizerError.inferenceFailed("Unexpected output shape \(dims), expected [\(expectedRows), \(expectedCols)]")
        }

        let maxIndex = (expectedRows - 1) * rowStride + (expectedCols - 1) * colStride
        guard rowStride >= 0, colStride >= 0, maxIndex >= 0 else {
            throw LocalDiarizerError.inferenceFailed("Invalid CoreML strides \(strides)")
        }

        var out = [Float](repeating: 0, count: expectedRows * expectedCols)
        switch multi.dataType {
        case .float32:
            try multi.withUnsafeBytes { rawBuf in
                let buf = rawBuf.bindMemory(to: Float.self)
                guard maxIndex < buf.count, let base = buf.baseAddress else {
                    throw LocalDiarizerError.inferenceFailed("Float32 buffer smaller than required strided bounds")
                }
                if colStride == 1 && rowStride == expectedCols {
                    out.withUnsafeMutableBufferPointer { dst in
                        if let dstBase = dst.baseAddress {
                            _ = memcpy(dstBase, base, expectedRows * expectedCols * MemoryLayout<Float>.size)
                        }
                    }
                } else {
                    for r in 0..<expectedRows {
                        let rOff = r * rowStride
                        let dstOff = r * expectedCols
                        for c in 0..<expectedCols {
                            out[dstOff + c] = base[rOff + c * colStride]
                        }
                    }
                }
            }
        case .float16:
            try multi.withUnsafeBytes { rawBuf in
                let buf = rawBuf.bindMemory(to: Float16.self)
                guard maxIndex < buf.count, let base = buf.baseAddress else {
                    throw LocalDiarizerError.inferenceFailed("Float16 buffer smaller than required strided bounds")
                }
                for r in 0..<expectedRows {
                    let rOff = r * rowStride
                    let dstOff = r * expectedCols
                    for c in 0..<expectedCols {
                        out[dstOff + c] = Float(base[rOff + c * colStride])
                    }
                }
            }
        case .double:
            try multi.withUnsafeBytes { rawBuf in
                let buf = rawBuf.bindMemory(to: Double.self)
                guard maxIndex < buf.count, let base = buf.baseAddress else {
                    throw LocalDiarizerError.inferenceFailed("Double buffer smaller than required strided bounds")
                }
                for r in 0..<expectedRows {
                    let rOff = r * rowStride
                    let dstOff = r * expectedCols
                    for c in 0..<expectedCols {
                        out[dstOff + c] = Float(base[rOff + c * colStride])
                    }
                }
            }
        default:
            throw LocalDiarizerError.inferenceFailed("Unsupported MLMultiArray dataType \(multi.dataType.rawValue)")
        }
        return out
    }

    // MARK: - Clustering & Alignment Helpers (deterministic, unit-testable)

    struct ClusteringOutcome {
        let speakerIndices: [Int?]
        let centroids: [[Float]]
    }

    /// Bounded-RAM O(n^2) weighted-centroid AHC with cooperative `Task.checkCancellation()`.
    /// Caps pairwise matrix inputs at `maxMatrixObservations` (2,400 -> <= 23 MB RAM even for 12-hour recordings),
    /// reassigning any overflow observations to the nearest major speaker centroid in O(n * k).
    /// `cosineThreshold` is the maximum cosine **distance** (`1 - cosineSimilarity`, default `0.58` -> min similarity `0.42`).
    static func clusterEmbeddings(
        embeddings: [[Float]],
        weights: [Float],
        cosineThreshold: Float = 0.58,
        expectedSpeakerCount: Int? = nil,
        frameDurationSeconds: Double = 10.0 / 589.0
    ) throws -> ClusteringOutcome {
        let totalN = embeddings.count
        guard totalN > 0 else {
            return ClusteringOutcome(speakerIndices: [], centroids: [])
        }
        let dim = embeddings[0].count
        guard dim > 0 else {
            return ClusteringOutcome(speakerIndices: Array(repeating: nil, count: totalN), centroids: [])
        }

        let safeWeights = weights.count == totalN ? weights : Array(repeating: 1, count: totalN)
        let maxMatrixObservations = 2_400
        let selectedOriginalIndices: [Int]
        let overflowOriginalIndices: [Int]
        if totalN > maxMatrixObservations {
            let ranked = (0..<totalN).sorted { safeWeights[$0] > safeWeights[$1] }
            selectedOriginalIndices = Array(ranked.prefix(maxMatrixObservations))
            overflowOriginalIndices = Array(ranked.dropFirst(maxMatrixObservations))
        } else {
            selectedOriginalIndices = Array(0..<totalN)
            overflowOriginalIndices = []
        }

        let n = selectedOriginalIndices.count
        var clusters: [[Int]] = (0..<n).map { [$0] }
        var centroids: [[Float]] = selectedOriginalIndices.map { l2Normalized(embeddings[$0]) }
        var clusterWeights: [Float] = selectedOriginalIndices.map { safeWeights[$0] }
        var isActive = [Bool](repeating: true, count: n)
        var activeCount = n

        // Precompute full pairwise similarity matrix once: O(n^2) with cached best-neighbor lookup per cluster.
        var simMatrix = [Float](repeating: -2.0, count: n * n)
        var bestPartner = [Int](repeating: -1, count: n)
        var bestPartnerSim = [Float](repeating: -2.0, count: n)

        for i in 0..<n {
            if i & 31 == 0 { try Task.checkCancellation() }
            let ci = centroids[i]
            let rowI = i * n
            for j in (i + 1)..<n {
                let s = cosineSimilarity(ci, centroids[j])
                simMatrix[rowI + j] = s
                simMatrix[j * n + i] = s
                if s > bestPartnerSim[i] {
                    bestPartnerSim[i] = s
                    bestPartner[i] = j
                }
                if s > bestPartnerSim[j] {
                    bestPartnerSim[j] = s
                    bestPartner[j] = i
                }
            }
        }

        func refreshBestNeighbor(for idx: Int) {
            var partner = -1
            var maxSim: Float = -2.0
            let row = idx * n
            for k in 0..<n where k != idx && isActive[k] {
                let s = simMatrix[row + k]
                if s > maxSim {
                    maxSim = s
                    partner = k
                }
            }
            bestPartner[idx] = partner
            bestPartnerSim[idx] = maxSim
        }

        func mergePair(_ i: Int, _ j: Int) {
            let wI = max(1, clusterWeights[i])
            let wJ = max(1, clusterWeights[j])
            var merged = [Float](repeating: 0, count: dim)
            for d in 0..<dim {
                merged[d] = centroids[i][d] * wI + centroids[j][d] * wJ
            }
            centroids[i] = l2Normalized(merged)
            clusters[i].append(contentsOf: clusters[j])
            clusters[j].removeAll(keepingCapacity: false)
            clusterWeights[i] = wI + wJ
            isActive[j] = false
            activeCount -= 1

            let newCentroid = centroids[i]
            let rowI = i * n
            var bestP = -1
            var bestS: Float = -2.0
            for k in 0..<n where k != i && isActive[k] {
                let s = cosineSimilarity(newCentroid, centroids[k])
                simMatrix[rowI + k] = s
                simMatrix[k * n + i] = s
                if s > bestS {
                    bestS = s
                    bestP = k
                }
                let prevBest = bestPartnerSim[k]
                if s >= prevBest {
                    // O(1) update even when old bestPartner was i or j (prevents O(n^3) rescan on identical embeddings!).
                    bestPartner[k] = i
                    bestPartnerSim[k] = s
                } else if bestPartner[k] == j || bestPartner[k] == i {
                    refreshBestNeighbor(for: k)
                }
            }
            bestPartner[i] = bestP
            bestPartnerSim[i] = bestS
        }

        let totalSpeechSeconds = Double(clusterWeights.reduce(0, +)) * frameDurationSeconds
        let minMajorSeconds = min(20.0, max(3.0, totalSpeechSeconds * 0.02))
        let expectedSoftFloorDistance: Float = max(cosineThreshold, 0.72) // min similarity 0.28

        while activeCount > 1 {
            try Task.checkCancellation()
            var bestI = -1
            var bestJ = -1
            var bestSim: Float = -2.0
            for i in 0..<n where isActive[i] {
                let p = bestPartner[i]
                if p >= 0 && isActive[p] && bestPartnerSim[i] > bestSim {
                    bestSim = bestPartnerSim[i]
                    bestI = min(i, p)
                    bestJ = max(i, p)
                }
            }
            guard bestI >= 0 && bestJ >= 0 else { break }

            let dist = 1.0 - bestSim
            if dist > cosineThreshold {
                if let expected = expectedSpeakerCount, expected >= 1, dist <= expectedSoftFloorDistance {
                    let majorCount = (0..<n).reduce(0) { acc, idx in
                        acc + ((isActive[idx] && Double(clusterWeights[idx]) * frameDurationSeconds >= minMajorSeconds) ? 1 : 0)
                    }
                    if majorCount <= expected {
                        break
                    }
                } else {
                    break
                }
            }
            mergePair(bestI, bestJ)
        }

        let activeIndices = (0..<n).filter { isActive[$0] }
            .sorted { clusterWeights[$0] > clusterWeights[$1] }

        let maxSpeakers: Int = {
            if let expected = expectedSpeakerCount, expected == 1 {
                return 2
            }
            return min(12, max(2, (expectedSpeakerCount ?? 10) + 2))
        }()

        var majorClusterIndices = activeIndices.filter {
            Double(clusterWeights[$0]) * frameDurationSeconds >= minMajorSeconds
        }
        if majorClusterIndices.isEmpty, let top = activeIndices.first {
            majorClusterIndices = [top]
        }
        if let expected = expectedSpeakerCount, expected >= 1, majorClusterIndices.count > expected {
            let cap = expected == 1 ? 1 : min(maxSpeakers, expected + 1)
            majorClusterIndices = Array(majorClusterIndices.prefix(cap))
        } else if majorClusterIndices.count > maxSpeakers {
            majorClusterIndices = Array(majorClusterIndices.prefix(maxSpeakers))
        }

        let majorCentroids = majorClusterIndices.map { centroids[$0] }
        let majorLookup: [Int: Int] = Dictionary(
            majorClusterIndices.enumerated().map { ($1, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var assigned: [Int?] = Array(repeating: nil, count: totalN)
        for cIdx in activeIndices {
            let members = clusters[cIdx]
            if let majorRank = majorLookup[cIdx] {
                for localIdx in members { assigned[selectedOriginalIndices[localIdx]] = majorRank }
            } else {
                for localIdx in members {
                    let origIdx = selectedOriginalIndices[localIdx]
                    var bestRank = 0
                    var bestSim: Float = -2.0
                    for (rank, cent) in majorCentroids.enumerated() {
                        let sim = cosineSimilarity(embeddings[origIdx], cent)
                        if sim > bestSim {
                            bestSim = sim
                            bestRank = rank
                        }
                    }
                    if bestSim >= 0.20 {
                        assigned[origIdx] = bestRank
                    }
                }
            }
        }
        for origIdx in overflowOriginalIndices {
            let emb = l2Normalized(embeddings[origIdx])
            var bestRank = 0
            var bestSim: Float = -2.0
            for (rank, cent) in majorCentroids.enumerated() {
                let sim = cosineSimilarity(emb, cent)
                if sim > bestSim {
                    bestSim = sim
                    bestRank = rank
                }
            }
            if bestSim >= 0.20 {
                assigned[origIdx] = bestRank
            }
        }

        return ClusteringOutcome(speakerIndices: assigned, centroids: majorCentroids)
    }

    /// Re-associates previously named speakers onto newly diarized profiles using **temporal overlap**
    /// (previous segments + previous voice sample clips vs new turns) rather than duration rank (`S1`/`S2`),
    /// preventing speaker name swaps when speech totals change across re-runs.
    static func matchPreservedSpeakerNames(
        previousProfiles: [MeetingSpeakerProfile],
        previousSegments: [MeetingSegment],
        newProfiles: [MeetingSpeakerProfile],
        newTurns: [DiarizedTurn]
    ) -> [MeetingSpeakerProfile] {
        let namedOld = previousProfiles.filter {
            !($0.displayName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        guard !namedOld.isEmpty, !newProfiles.isEmpty, !newTurns.isEmpty else {
            return newProfiles
        }

        var oldSpansByID: [String: [(Double, Double)]] = [:]
        for seg in previousSegments where seg.isSpeech {
            guard let spkID = seg.speakerID else { continue }
            let end = seg.endTimestamp.flatMap { $0 > seg.timestamp ? $0 : nil } ?? (seg.timestamp + 5.0)
            oldSpansByID[spkID, default: []].append((seg.timestamp, end))
        }
        for profile in namedOld {
            if profile.sampleEndSeconds > profile.sampleStartSeconds {
                oldSpansByID[profile.id, default: []].append((profile.sampleStartSeconds, profile.sampleEndSeconds))
            }
        }

        let turnsByNewID = Dictionary(grouping: newTurns, by: \.speakerID)
        struct PairScore {
            let oldName: String
            let oldID: String
            let newID: String
            let overlap: Double
        }

        var candidates: [PairScore] = []
        for old in namedOld {
            guard let name = old.displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty,
                  let oldSpans = oldSpansByID[old.id], !oldSpans.isEmpty else { continue }
            let sortedOld = oldSpans.sorted { $0.0 < $1.0 }
            let oldTotal = sortedOld.reduce(0.0) { $0 + max(0, $1.1 - $1.0) }
            let minRequired = min(1.5, max(0.6, oldTotal * 0.35))

            for newP in newProfiles {
                guard let turns = turnsByNewID[newP.id], !turns.isEmpty else { continue }
                let sortedTurns = turns.sorted { $0.start < $1.start }
                var overlap: Double = 0
                var i = 0
                var j = 0
                while i < sortedOld.count && j < sortedTurns.count {
                    let a = sortedOld[i]
                    let b = sortedTurns[j]
                    let ov = min(a.1, b.end) - max(a.0, b.start)
                    if ov > 0 { overlap += ov }
                    if a.1 < b.end { i += 1 } else { j += 1 }
                }
                if overlap >= minRequired {
                    candidates.append(PairScore(oldName: name, oldID: old.id, newID: newP.id, overlap: overlap))
                }
            }
        }

        candidates.sort { $0.overlap > $1.overlap }
        var matchedOld = Set<String>()
        var assignedNameForNew: [String: String] = [:]
        for pair in candidates {
            guard !matchedOld.contains(pair.oldID), assignedNameForNew[pair.newID] == nil else { continue }
            matchedOld.insert(pair.oldID)
            assignedNameForNew[pair.newID] = pair.oldName
        }

        return newProfiles.map { profile in
            var copy = profile
            copy.displayName = assignedNameForNew[profile.id]
            return copy
        }
    }

    /// Bridges short same-speaker pauses (<= 0.8 s) and sorts chronological turns cleanly.
    static func smoothTurns(_ raw: [DiarizedTurn], maxBridgeGap: TimeInterval = 0.8) -> [DiarizedTurn] {
        let sorted = raw.sorted { $0.start < $1.start }
        var merged: [DiarizedTurn] = []
        for turn in sorted {
            if let last = merged.last,
               last.speakerID == turn.speakerID,
               turn.start <= last.end + maxBridgeGap {
                merged[merged.count - 1] = DiarizedTurn(
                    speakerID: last.speakerID,
                    start: last.start,
                    end: max(last.end, turn.end)
                )
            } else {
                merged.append(turn)
            }
        }
        return merged.filter { ($0.end - $0.start) >= 0.4 }
    }

    /// Builds speaker-tagged `MeetingSegment`s directly from word-level TinyASR timestamps + diarized turns,
    /// splitting cleanly at speaker transitions so multi-speaker 25 s windows are never flattened onto one voice.
    static func buildSpeakerAlignedSegments(
        from words: [TimedASRWord],
        languageCode: String,
        turns: [DiarizedTurn],
        profiles: [MeetingSpeakerProfile],
        leadSilenceSeconds: Double = 0.3
    ) -> [MeetingSegment] {
        guard !words.isEmpty else { return [] }
        guard !turns.isEmpty else {
            return TinyASRFormatter.buildTimedSegments(
                from: words,
                languageCode: languageCode,
                audioOffset: 0,
                leadSilenceSeconds: leadSilenceSeconds
            )
        }

        let sortedTurns = turns.sorted { $0.start < $1.start }
        let nameByID = Dictionary(
            profiles.compactMap { p -> (String, String)? in
                guard let name = p.displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
                return (p.id, name)
            },
            uniquingKeysWith: { first, _ in first }
        )

        var turnCursor = 0
        func speakerAt(_ t: Double) -> String? {
            while turnCursor < sortedTurns.count && sortedTurns[turnCursor].end < t - 2.0 {
                turnCursor += 1
            }
            var bestID: String? = nil
            var bestDist = Double.infinity
            var idx = turnCursor
            while idx < sortedTurns.count {
                let turn = sortedTurns[idx]
                if turn.start > t + 2.0 { break }
                if t >= turn.start && t <= turn.end {
                    return turn.speakerID
                }
                let dist = t < turn.start ? (turn.start - t) : (t - turn.end)
                if dist < bestDist {
                    bestDist = dist
                    bestID = turn.speakerID
                }
                idx += 1
            }
            return bestDist <= 1.5 ? bestID : nil
        }

        // Partition words into contiguous runs of the same diarized speaker (bridging unattributed single words).
        var runs: [(speakerID: String?, words: [TimedASRWord])] = []
        var lastKnownSpeaker: String? = nil
        for word in words {
            let wordTime: Double? = {
                if let s = word.start, s.isFinite {
                    let e = (word.end?.isFinite == true) ? max(s, word.end!) : s
                    return max(0, ((s + e) * 0.5) - leadSilenceSeconds)
                }
                return nil
            }()
            let spk = wordTime.flatMap { speakerAt($0) } ?? lastKnownSpeaker
            if let spk { lastKnownSpeaker = spk }

            // Do NOT let TinyPar's post-newline `join: true` glue a new paragraph's first word onto the previous speaker.
            if var last = runs.last {
                let prevEndedParagraph = last.words.last?.text.contains("\n") ?? false
                let inlineJoin = word.join && !word.text.contains("\n") && !prevEndedParagraph
                if last.speakerID == spk || inlineJoin {
                    last.words.append(word)
                    runs[runs.count - 1] = last
                    continue
                }
            }
            runs.append((spk, [word]))
        }

        var output: [MeetingSegment] = []
        for run in runs {
            let segs = TinyASRFormatter.buildTimedSegments(
                from: run.words,
                languageCode: languageCode,
                audioOffset: 0,
                leadSilenceSeconds: leadSilenceSeconds
            )
            for var seg in segs {
                seg.speakerID = run.speakerID
                seg.speakerName = run.speakerID.flatMap { nameByID[$0] }
                output.append(seg)
            }
        }
        return output
    }

    /// O(N + M) two-pointer speaker assignment onto existing timed `MeetingSegment`s.
    /// Leaves legacy coarse/un-timed segments unattributed when timestamps collide or span multiple voices ambiguously.
    static func assignSpeakers(
        to segments: [MeetingSegment],
        turns: [DiarizedTurn],
        profiles: [MeetingSpeakerProfile]
    ) -> [MeetingSegment] {
        guard !segments.isEmpty, !turns.isEmpty else { return segments }
        let sortedTurns = turns.sorted { $0.start < $1.start }
        let nameByID = Dictionary(
            profiles.compactMap { p -> (String, String)? in
                guard let name = p.displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
                return (p.id, name)
            },
            uniquingKeysWith: { first, _ in first }
        )

        // Require meaningful timestamp granularity before tagging segments (prevents bogus labels on legacy 00:00 dumps).
        let speechIndices = segments.indices.filter { segments[$0].isSpeech }
        let distinctSpeechTimestamps = Set(speechIndices.map { Int(segments[$0].timestamp.rounded()) })
        let hasGranularTimeline = distinctSpeechTimestamps.count >= 2
            || speechIndices.contains { segments[$0].endTimestamp != nil }
        guard hasGranularTimeline else {
            return segments
        }

        // Order speech segment indices chronologically so we can walk `sortedTurns` with a monotonic two-pointer cursor.
        let orderedSpeech = speechIndices.sorted { segments[$0].timestamp < segments[$1].timestamp }
        var result = segments
        var turnStartCursor = 0

        for pos in 0..<orderedSpeech.count {
            let idx = orderedSpeech[pos]
            let seg = segments[idx]
            let segStart = seg.timestamp

            let inferredEnd: TimeInterval? = {
                if let e = seg.endTimestamp, e > segStart { return e }
                if pos + 1 < orderedSpeech.count {
                    let nextStart = segments[orderedSpeech[pos + 1]].timestamp
                    if nextStart > segStart {
                        return nextStart
                    }
                    // Duplicate timestamp with no explicit end -> ambiguous legacy segment
                    return nil
                }
                // Final segment without endTimestamp -> bound conservatively
                return segStart + 25.0
            }()

            guard let segEnd = inferredEnd, segEnd > segStart else {
                var cleared = seg
                cleared.speakerID = nil
                cleared.speakerName = nil
                result[idx] = cleared
                continue
            }

            let isCoarseUntimed = (seg.endTimestamp == nil) && ((segEnd - segStart) > 90.0)

            while turnStartCursor < sortedTurns.count && sortedTurns[turnStartCursor].end <= segStart - 2.5 {
                turnStartCursor += 1
            }

            var overlapBySpeaker: [String: TimeInterval] = [:]
            var totalOverlap: TimeInterval = 0
            var scan = turnStartCursor
            while scan < sortedTurns.count {
                let turn = sortedTurns[scan]
                if turn.start >= segEnd { break }
                if turn.end > segStart {
                    let overlap = min(segEnd, turn.end) - max(segStart, turn.start)
                    if overlap > 0 {
                        overlapBySpeaker[turn.speakerID, default: 0] += overlap
                        totalOverlap += overlap
                    }
                }
                scan += 1
            }

            let chosenSpeakerID: String?
            if let best = overlapBySpeaker.max(by: { $0.value < $1.value }) {
                if isCoarseUntimed && totalOverlap > 0 && (best.value / totalOverlap) < 0.70 {
                    // Long untimed multi-speaker block -> leave unattributed instead of mislabeling all voices as one.
                    chosenSpeakerID = nil
                } else {
                    chosenSpeakerID = best.key
                }
            } else if !isCoarseUntimed {
                let mid = (segStart + segEnd) * 0.5
                var nearestID: String? = nil
                var nearestDist = Double.infinity
                var nearScan = turnStartCursor
                while nearScan < sortedTurns.count {
                    let turn = sortedTurns[nearScan]
                    if turn.start > mid + 2.5 { break }
                    let dist = (mid < turn.start) ? (turn.start - mid) : (mid > turn.end ? mid - turn.end : 0)
                    if dist < nearestDist {
                        nearestDist = dist
                        nearestID = turn.speakerID
                    }
                    nearScan += 1
                }
                chosenSpeakerID = nearestDist <= 2.5 ? nearestID : nil
            } else {
                chosenSpeakerID = nil
            }

            var updated = seg
            updated.speakerID = chosenSpeakerID
            updated.speakerName = chosenSpeakerID.flatMap { nameByID[$0] }
            result[idx] = updated
        }

        return result
    }

    static func l2Normalized(_ vector: [Float]) -> [Float] {
        guard !vector.isEmpty else { return [] }
        var sumSq: Float = 0
        vDSP_svesq(vector, 1, &sumSq, vDSP_Length(vector.count))
        let norm = sqrt(max(sumSq, 1e-12))
        var inv = 1.0 / norm
        var out = [Float](repeating: 0, count: vector.count)
        vDSP_vsmul(vector, 1, &inv, &out, 1, vDSP_Length(vector.count))
        return out
    }

    static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        return dot
    }
}
