import AVFoundation
import Foundation
import Observation

/// Streams 16 kHz mono samples directly to CAF on disk (single file or rotating 5-minute Int16 CAF segments
/// inside a durable session directory) so multi-hour meetings keep tiny flat RAM and survive abrupt termination.
final class DiskAudioStreamWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ca.gth.vokel.diskWriter", qos: .utility)
    private let processingFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!
    private let fileSettings: [String: Any]
    private var file: AVAudioFile?
    private let sessionDirectory: URL?
    private let maxFramesPerSegment: Int64
    private var currentSegmentFrames: Int64 = 0
    private var segmentIndex: Int = 0
    private var writtenURLs: [URL] = []
    private var totalFrameCount: Int64 = 0
    private var reportedWriteError = false

    let tempURL: URL
    var onWriteError: (@Sendable (String) -> Void)?

    /// Single-file Float32 CAF writer (kept for direct tests & short temporary streams).
    init(tempURL: URL) throws {
        self.tempURL = tempURL
        self.sessionDirectory = nil
        self.maxFramesPerSegment = Int64.max
        self.fileSettings = processingFormat.settings
        try? FileManager.default.removeItem(at: tempURL)
        self.file = try AVAudioFile(
            forWriting: tempURL,
            settings: fileSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        self.writtenURLs = [tempURL]
    }

    /// Durable rotating Int16 PCM CAF writer (~115 MB/h, rotating every `segmentDurationSeconds` so
    /// prior closed segments stay readable even after a sudden OS kill).
    init(sessionDirectory: URL, segmentDurationSeconds: Int = 300) throws {
        try FileManager.default.createDirectory(at: sessionDirectory, withIntermediateDirectories: true)
        self.sessionDirectory = sessionDirectory
        self.maxFramesPerSegment = Int64(max(10, segmentDurationSeconds)) * 16_000
        self.fileSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let firstURL = sessionDirectory.appendingPathComponent("audio-0001.caf")
        self.tempURL = firstURL
        self.segmentIndex = 1
        try? FileManager.default.removeItem(at: firstURL)
        self.file = try AVAudioFile(
            forWriting: firstURL,
            settings: fileSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        self.writtenURLs = [firstURL]
    }

    private func rotateSegmentLocked() throws {
        guard let dir = sessionDirectory else { return }
        file = nil // Closes and flushes header of the completed segment
        segmentIndex += 1
        currentSegmentFrames = 0
        let nextURL = dir.appendingPathComponent(String(format: "audio-%04d.caf", segmentIndex))
        try? FileManager.default.removeItem(at: nextURL)
        file = try AVAudioFile(
            forWriting: nextURL,
            settings: fileSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        writtenURLs.append(nextURL)
    }

    func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            if self.sessionDirectory != nil,
               self.currentSegmentFrames >= self.maxFramesPerSegment {
                do {
                    try self.rotateSegmentLocked()
                } catch {
                    if !self.reportedWriteError {
                        self.reportedWriteError = true
                        self.onWriteError?(error.localizedDescription)
                    }
                    return
                }
            }
            guard let file = self.file else { return }
            let count = AVAudioFrameCount(samples.count)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: self.processingFormat, frameCapacity: count) else { return }
            buffer.frameLength = count
            samples.withUnsafeBufferPointer { ptr in
                if let base = ptr.baseAddress {
                    buffer.floatChannelData![0].update(from: base, count: samples.count)
                }
            }
            do {
                try file.write(from: buffer)
                self.totalFrameCount += Int64(samples.count)
                self.currentSegmentFrames += Int64(samples.count)
            } catch {
                if !self.reportedWriteError {
                    self.reportedWriteError = true
                    self.onWriteError?(error.localizedDescription)
                }
            }
        }
    }

    func finish() async -> Int64 {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: 0)
                    return
                }
                self.file = nil
                continuation.resume(returning: self.totalFrameCount)
            }
        }
    }

    func completedFileURLs() async -> [URL] {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: [])
                    return
                }
                let existing = self.writtenURLs.filter { FileManager.default.fileExists(atPath: $0.path) }
                continuation.resume(returning: existing)
            }
        }
    }
}

/// Durable on-disk write-ahead journal for active meetings under `Application Support/Vokel/ActiveSessions/<UUID>/`.
/// Preserves metadata, segments, markers, and rotating audio segments across unexpected iOS kills.
struct MeetingSessionManifest: Codable, Equatable, Sendable {
    let sessionID: UUID
    let createdAt: Date
    let title: String
    let languageCode: String
    let candidateLanguageCodes: [String]
    let generateReport: Bool
    let saveAudio: Bool
    let participants: [String]?
    let meetingVocabulary: [String]?
    let reportTemplate: MeetingReportTemplate?

    init(
        sessionID: UUID,
        createdAt: Date,
        title: String,
        languageCode: String,
        candidateLanguageCodes: [String],
        generateReport: Bool,
        saveAudio: Bool,
        participants: [String]? = nil,
        meetingVocabulary: [String]? = nil,
        reportTemplate: MeetingReportTemplate? = nil
    ) {
        self.sessionID = sessionID
        self.createdAt = createdAt
        self.title = title
        self.languageCode = languageCode
        self.candidateLanguageCodes = candidateLanguageCodes
        self.generateReport = generateReport
        self.saveAudio = saveAudio
        self.participants = participants
        self.meetingVocabulary = meetingVocabulary
        self.reportTemplate = reportTemplate
    }
}

struct RecoveredMeetingSession: Sendable {
    let manifest: MeetingSessionManifest
    let directory: URL
    let segments: [MeetingSegment]
    let markers: [MeetingMarker]
    let audioSegmentURLs: [URL]
}

final class MeetingSessionJournal: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ca.gth.vokel.meetingJournal", qos: .utility)
    let sessionID: UUID
    let directory: URL
    private let segmentsURL: URL
    private let markersURL: URL

    static var sessionsRootDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = support
            .appendingPathComponent("Vokel", isDirectory: true)
            .appendingPathComponent("ActiveSessions", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    init(manifest: MeetingSessionManifest, rootDirectory: URL = MeetingSessionJournal.sessionsRootDirectory) throws {
        self.sessionID = manifest.sessionID
        self.directory = rootDirectory.appendingPathComponent(manifest.sessionID.uuidString, isDirectory: true)
        self.segmentsURL = directory.appendingPathComponent("segments.jsonl")
        self.markersURL = directory.appendingPathComponent("markers.jsonl")

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let manifestURL = directory.appendingPathComponent("manifest.json")
        let data = try JSONEncoder().encode(manifest)
        try data.write(to: manifestURL, options: .atomic)
    }

    func appendSegment(_ segment: MeetingSegment) {
        appendJSONLine(segment, to: segmentsURL)
    }

    func rewriteSegments(_ segments: [MeetingSegment]) {
        queue.async { [segmentsURL] in
            let encoder = JSONEncoder()
            var out = Data()
            for seg in segments {
                if let line = try? encoder.encode(seg) {
                    out.append(line)
                    out.append(0x0A)
                }
            }
            try? out.write(to: segmentsURL, options: .atomic)
        }
    }

    func appendMarker(_ marker: MeetingMarker) {
        appendJSONLine(marker, to: markersURL)
    }

    private func appendJSONLine<T: Encodable>(_ value: T, to url: URL) {
        guard let encoded = try? JSONEncoder().encode(value) else { return }
        var line = encoded
        line.append(0x0A)
        queue.async {
            let fm = FileManager.default
            if !fm.fileExists(atPath: url.path) {
                try? line.write(to: url, options: .atomic)
                return
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: line)
            }
        }
    }

    func flush() async {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume()
            }
        }
    }

    func remove() {
        let dir = directory
        queue.async {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    static func removeDirectory(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }

    /// Scans `ActiveSessions/` at app launch for any unfinalized meeting directories left behind by a crash/kill.
    static func discoverOrphanedSessions(
        excluding activeID: UUID? = nil,
        rootDirectory: URL = sessionsRootDirectory
    ) -> [RecoveredMeetingSession] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let decoder = JSONDecoder()
        var recovered: [RecoveredMeetingSession] = []

        for dir in dirs {
            let manifestURL = dir.appendingPathComponent("manifest.json")
            guard let manifestData = try? Data(contentsOf: manifestURL),
                  let manifest = try? decoder.decode(MeetingSessionManifest.self, from: manifestData) else {
                continue
            }
            if manifest.sessionID == activeID { continue }

            let segments: [MeetingSegment] = decodeJSONLines(
                from: dir.appendingPathComponent("segments.jsonl"),
                as: MeetingSegment.self,
                decoder: decoder
            )
            let markers: [MeetingMarker] = decodeJSONLines(
                from: dir.appendingPathComponent("markers.jsonl"),
                as: MeetingMarker.self,
                decoder: decoder
            )
            let audioFiles = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
                .filter { $0.pathExtension.lowercased() == "caf" }
                .filter { ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 1024 }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }

            if segments.isEmpty && markers.isEmpty && audioFiles.isEmpty {
                try? fm.removeItem(at: dir)
                continue
            }

            recovered.append(RecoveredMeetingSession(
                manifest: manifest,
                directory: dir,
                segments: segments,
                markers: markers,
                audioSegmentURLs: audioFiles
            ))
        }

        return recovered.sorted { $0.manifest.createdAt < $1.manifest.createdAt }
    }

    private static func decodeJSONLines<T: Decodable>(
        from url: URL,
        as type: T.Type,
        decoder: JSONDecoder
    ) -> [T] {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var items: [T] = []
        for line in raw.split(whereSeparator: \.isNewline) {
            if let data = line.data(using: .utf8),
               let obj = try? decoder.decode(T.self, from: data) {
                items.append(obj)
            }
        }
        return items
    }
}

/// Manages local on-device M4A (AAC 16 kHz mono) audio recordings associated with DictationRecords.
enum AudioStorage {
    static var recordingsDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let appDir = support.appendingPathComponent("Vokel", isDirectory: true)
        let legacyDir = support.appendingPathComponent("TinyDictate", isDirectory: true)
        if !FileManager.default.fileExists(atPath: appDir.path),
           FileManager.default.fileExists(atPath: legacyDir.path) {
            try? FileManager.default.moveItem(at: legacyDir, to: appDir)
        }
        let dir = appDir.appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func fileURL(for filename: String, directory: URL = recordingsDirectory) -> URL {
        directory.appendingPathComponent(filename)
    }

    /// Encodes a single CAF stream into AAC `.m4a` and deletes the temporary CAF on success.
    static func encodeCAFToM4A(
        cafURL: URL,
        recordID: UUID,
        directory: URL = recordingsDirectory
    ) throws -> String {
        try encodeCAFSegmentsToM4A(
            cafURLs: [cafURL],
            recordID: recordID,
            directory: directory,
            deleteSourceOnSuccess: true
        )
    }

    /// Encodes one or more disk-backed 16 kHz mono CAF segments into a single compact AAC `.m4a` (~360 KB/min)
    /// in 2-second blocks (~128 KB RAM). Fails closed on any read error unless `allowTruncatedFinalSegment == true`.
    static func encodeCAFSegmentsToM4A(
        cafURLs: [URL],
        recordID: UUID,
        directory: URL = recordingsDirectory,
        deleteSourceOnSuccess: Bool = false,
        allowTruncatedFinalSegment: Bool = false
    ) throws -> String {
        try encodeCAFSegmentsToM4AWithStatus(
            cafURLs: cafURLs,
            recordID: recordID,
            directory: directory,
            deleteSourceOnSuccess: deleteSourceOnSuccess,
            allowTruncatedFinalSegment: allowTruncatedFinalSegment
        ).filename
    }

    static func encodeCAFSegmentsToM4AWithStatus(
        cafURLs: [URL],
        recordID: UUID,
        directory: URL = recordingsDirectory,
        deleteSourceOnSuccess: Bool = false,
        allowTruncatedFinalSegment: Bool = false
    ) throws -> (filename: String, hadReadError: Bool) {
        guard !cafURLs.isEmpty else {
            throw NSError(domain: "Vokel", code: 1)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let filename = "\(recordID.uuidString).m4a"
        let destURL = directory.appendingPathComponent(filename)
        let tempURL = directory.appendingPathComponent("\(recordID.uuidString).tmp.m4a")
        try? FileManager.default.removeItem(at: tempURL)

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 48_000
        ]

        var totalWrittenFrames: Int64 = 0
        var hadReadError = false
        do {
            let writer = try AVAudioFile(
                forWriting: tempURL,
                settings: outputSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            let chunkSize: AVAudioFrameCount = 32_000 // 2 s blocks -> constant ~128 KB RAM
            for (idx, url) in cafURLs.enumerated() {
                let isLastSegment = (idx == cafURLs.count - 1)
                let reader: AVAudioFile
                do {
                    reader = try AVAudioFile(forReading: url)
                } catch {
                    // Fail closed if any segment cannot be opened (never delete originals after a partial encode).
                    throw error
                }
                guard let buffer = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: chunkSize) else {
                    throw NSError(domain: "Vokel", code: 4)
                }
                while reader.framePosition < reader.length {
                    buffer.frameLength = 0
                    do {
                        try reader.read(into: buffer, frameCount: chunkSize)
                    } catch {
                        if allowTruncatedFinalSegment && isLastSegment && totalWrittenFrames > 0 {
                            hadReadError = true
                            break // Salvage readable prefix ONLY during explicit crash recovery; callers keep originals when hadReadError == true.
                        }
                        throw error
                    }
                    if buffer.frameLength == 0 { break }
                    try writer.write(from: buffer)
                    totalWrittenFrames += Int64(buffer.frameLength)
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }

        guard totalWrittenFrames > 0 else {
            try? FileManager.default.removeItem(at: tempURL)
            throw NSError(domain: "Vokel", code: 3)
        }

        if FileManager.default.fileExists(atPath: destURL.path) {
            try FileManager.default.removeItem(at: destURL)
        }
        try FileManager.default.moveItem(at: tempURL, to: destURL)
        if deleteSourceOnSuccess && !hadReadError {
            for url in cafURLs {
                try? FileManager.default.removeItem(at: url)
            }
        }
        return (filename, hadReadError)
    }

    /// Probes the total readable audio duration across one or more CAF segments in seconds.
    static func totalDurationSeconds(of cafURLs: [URL]) -> Double {
        var total = 0.0
        for url in cafURLs {
            if let file = try? AVAudioFile(forReading: url), file.fileFormat.sampleRate > 0 {
                total += Double(file.length) / file.fileFormat.sampleRate
            }
        }
        return total
    }

    static let maxImportAudioBytes: UInt64 = 500 * 1024 * 1024
    static let maxImportDurationSeconds: Double = 12 * 3600

    /// Probes the readable duration in seconds of a single audio file (`.m4a`, `.wav`, `.mp3`, `.caf`, `.aiff`).
    static func probeAudioDuration(at url: URL) -> Double? {
        guard let file = try? AVAudioFile(forReading: url),
              file.fileFormat.sampleRate > 0,
              file.length > 0 else {
            return nil
        }
        let duration = Double(file.length) / file.fileFormat.sampleRate
        guard duration.isFinite, duration > 0 else { return nil }
        return duration
    }

    /// Streams any `AVAudioFile`-readable audio file in bounded-RAM 16 kHz mono Float32 chunks.
    /// Properly downmixes multi-channel (stereo+) audio, propagates all read/conversion errors,
    /// and honors cooperative Swift `Task` cancellation between chunks.
    static func stream16kMonoChunks(
        from url: URL,
        chunkFrames: AVAudioFrameCount = 32_000,
        maxTotalFrames: Int? = nil,
        onChunk: (UnsafeBufferPointer<Float>) throws -> Void
    ) throws {
        let reader = try AVAudioFile(forReading: url)
        guard reader.length > 0, reader.fileFormat.sampleRate > 0 else {
            throw NSError(domain: "Vokel.AudioStorage", code: 10)
        }
        let srcFormat = reader.processingFormat
        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )!

        var emittedTotal = 0

        if srcFormat.sampleRate == 16_000
            && srcFormat.channelCount == 1
            && srcFormat.commonFormat == .pcmFormatFloat32 {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: chunkFrames) else {
                throw NSError(domain: "Vokel.AudioStorage", code: 11)
            }
            while reader.framePosition < reader.length {
                try Task.checkCancellation()
                if let cap = maxTotalFrames, emittedTotal >= cap { break }
                buffer.frameLength = 0
                try reader.read(into: buffer, frameCount: chunkFrames)
                guard buffer.frameLength > 0, let ch = buffer.floatChannelData?[0] else { break }
                let count: Int
                if let cap = maxTotalFrames {
                    count = min(Int(buffer.frameLength), cap - emittedTotal)
                } else {
                    count = Int(buffer.frameLength)
                }
                if count <= 0 { break }
                try onChunk(UnsafeBufferPointer(start: ch, count: count))
                emittedTotal += count
            }
            return
        }

        // Convert to mono Float32 at source sample rate first (manual average guarantees ALL channels,
        // including right-channel-only speech or >2 channels, are preserved without channel dropping),
        // then resample cleanly to 16 kHz if sample rates differ.
        let monoSourceFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: srcFormat.sampleRate,
            channels: 1,
            interleaved: false
        )!

        guard let converter = AVAudioConverter(from: monoSourceFormat, to: targetFormat) else {
            throw NSError(domain: "Vokel.AudioStorage", code: 12)
        }
        converter.downmix = true

        let inChunkFrames: AVAudioFrameCount = 32_768
        guard let rawBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: inChunkFrames),
              let monoBuffer = AVAudioPCMBuffer(pcmFormat: monoSourceFormat, frameCapacity: inChunkFrames),
              let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: chunkFrames) else {
            throw NSError(domain: "Vokel.AudioStorage", code: 13)
        }

        var reachedEOF = false
        var readError: Error? = nil
        while true {
            try Task.checkCancellation()
            if let cap = maxTotalFrames, emittedTotal >= cap { break }
            outBuffer.frameLength = 0
            var convError: NSError?
            let status = converter.convert(to: outBuffer, error: &convError) { requestedPackets, outStatus in
                if readError != nil || reachedEOF || reader.framePosition >= reader.length {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let toRead = min(inChunkFrames, max(1, requestedPackets))
                rawBuffer.frameLength = 0
                do {
                    try reader.read(into: rawBuffer, frameCount: toRead)
                } catch {
                    readError = error
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let frames = Int(rawBuffer.frameLength)
                if frames == 0 {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                monoBuffer.frameLength = rawBuffer.frameLength
                if let dst = monoBuffer.floatChannelData?[0] {
                    let chCount = Int(srcFormat.channelCount)
                    if chCount == 1, let src0 = rawBuffer.floatChannelData?[0] {
                        dst.update(from: src0, count: frames)
                    } else if chCount > 1, let channels = rawBuffer.floatChannelData {
                        let scale = 1.0 / Float(chCount)
                        for i in 0..<frames {
                            var sum: Float = 0
                            for c in 0..<chCount {
                                sum += channels[c][i]
                            }
                            dst[i] = sum * scale
                        }
                    } else {
                        readError = NSError(domain: "Vokel.AudioStorage", code: 14)
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                }
                outStatus.pointee = .haveData
                return monoBuffer
            }

            if let readError {
                throw readError
            }
            if let convError {
                throw convError
            }
            if status == .error {
                throw NSError(domain: "Vokel.AudioStorage", code: 15)
            }

            if outBuffer.frameLength > 0, let ch = outBuffer.floatChannelData?[0] {
                let count: Int
                if let cap = maxTotalFrames {
                    count = min(Int(outBuffer.frameLength), cap - emittedTotal)
                } else {
                    count = Int(outBuffer.frameLength)
                }
                if count > 0 {
                    try onChunk(UnsafeBufferPointer(start: ch, count: count))
                    emittedTotal += count
                }
            }

            if status == .endOfStream {
                break
            }
            if outBuffer.frameLength == 0 && reachedEOF {
                break
            }
        }
    }

    /// Imports an external audio file (`.m4a`, `.mp3`, `.wav`, `.caf`, `.aiff`, `.aac`) into local
    /// `Recordings/<recordID>.m4a` storage using bounded streaming I/O (zero full-file RAM spikes).
    /// Verifies actual audio frame decoding, duration bounds, output size bounds, and transcoded duration parity.
    static func importAudioFile(
        from sourceURL: URL,
        recordID: UUID,
        directory: URL = recordingsDirectory,
        maxBytes: UInt64 = maxImportAudioBytes,
        maxDurationSeconds: Double = maxImportDurationSeconds
    ) throws -> (filename: String, durationSeconds: Double) {
        let fm = FileManager.default
        let vals = try sourceURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard vals.isRegularFile == true, vals.isSymbolicLink != true else {
            throw NSError(domain: "Vokel.AudioStorage", code: 20)
        }
        if let size = vals.fileSize, UInt64(max(0, size)) > maxBytes {
            throw NSError(domain: "Vokel.AudioStorage", code: 21)
        }

        // Verify source audio is genuinely readable and within duration cap before copying/transcoding.
        let sourceAudio = try AVAudioFile(forReading: sourceURL)
        guard sourceAudio.length > 0, sourceAudio.fileFormat.sampleRate > 0 else {
            throw NSError(domain: "Vokel.AudioStorage", code: 22)
        }
        let sourceDuration = Double(sourceAudio.length) / sourceAudio.fileFormat.sampleRate
        guard sourceDuration.isFinite, sourceDuration > 0, sourceDuration <= maxDurationSeconds else {
            throw NSError(domain: "Vokel.AudioStorage", code: 25)
        }

        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let filename = "\(recordID.uuidString).m4a"
        let destURL = directory.appendingPathComponent(filename)
        let tempURL = directory.appendingPathComponent("\(recordID.uuidString).import.tmp.m4a")
        try? fm.removeItem(at: tempURL)
        defer { try? fm.removeItem(at: tempURL) }

        let verifiedDuration: Double
        if sourceURL.pathExtension.lowercased() == "m4a" {
            // Preserve M4A container without unnecessary re-encoding via bounded 64 KB copy.
            let reader = try FileHandle(forReadingFrom: sourceURL)
            defer { try? reader.close() }
            fm.createFile(atPath: tempURL.path, contents: nil)
            let writer = try FileHandle(forWritingTo: tempURL)
            var writerClosed = false
            defer {
                if !writerClosed { try? writer.close() }
            }

            var copiedBytes: UInt64 = 0
            while true {
                try Task.checkCancellation()
                let stop: Bool = try autoreleasepool {
                    let chunk = try reader.read(upToCount: 65_536) ?? Data()
                    if chunk.isEmpty { return true }
                    copiedBytes += UInt64(chunk.count)
                    if copiedBytes > maxBytes {
                        throw NSError(domain: "Vokel.AudioStorage", code: 21)
                    }
                    try writer.write(contentsOf: chunk)
                    return false
                }
                if stop { break }
            }
            try writer.synchronize()
            try writer.close()
            writerClosed = true

            // Verify actual audio frame decoding on the copied M4A (not just container metadata).
            let verified = try AVAudioFile(forReading: tempURL)
            guard verified.length > 0, verified.fileFormat.sampleRate > 0 else {
                throw NSError(domain: "Vokel.AudioStorage", code: 23)
            }
            let probeCount: AVAudioFrameCount = min(4096, AVAudioFrameCount(min(verified.length, 4096)))
            guard let probeBuf = AVAudioPCMBuffer(pcmFormat: verified.processingFormat, frameCapacity: probeCount) else {
                throw NSError(domain: "Vokel.AudioStorage", code: 23)
            }
            try verified.read(into: probeBuf, frameCount: probeCount)
            guard probeBuf.frameLength > 0 else {
                throw NSError(domain: "Vokel.AudioStorage", code: 23)
            }
            verifiedDuration = Double(verified.length) / verified.fileFormat.sampleRate
        } else {
            // Stream-transcode non-M4A audio (WAV, MP3, CAF, AIFF, AAC) to compact 16 kHz mono AAC M4A.
            let pcmFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 16_000,
                channels: 1,
                interleaved: false
            )!
            let outputSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 48_000
            ]
            let maxDecodedFrames = Int64(maxDurationSeconds * 16_000.0) + 32_000
            var writtenFrames: Int64 = 0
            do {
                let writer = try AVAudioFile(
                    forWriting: tempURL,
                    settings: outputSettings,
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
                try stream16kMonoChunks(from: sourceURL, chunkFrames: 32_000) { chunk in
                    guard !chunk.isEmpty,
                          let writeBuf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(chunk.count)),
                          let base = chunk.baseAddress else {
                        return
                    }
                    writtenFrames += Int64(chunk.count)
                    if writtenFrames > maxDecodedFrames {
                        throw NSError(domain: "Vokel.AudioStorage", code: 25)
                    }
                    writeBuf.frameLength = AVAudioFrameCount(chunk.count)
                    writeBuf.floatChannelData![0].update(from: base, count: chunk.count)
                    try writer.write(from: writeBuf)
                }
            }
            guard writtenFrames > 0 else {
                throw NSError(domain: "Vokel.AudioStorage", code: 24)
            }

            // Re-open finalized M4A output to check output byte cap, real frame decode, and duration parity.
            let outSize = (try? tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { UInt64(max(0, $0)) } ?? 0
            guard outSize > 0, outSize <= maxBytes else {
                throw NSError(domain: "Vokel.AudioStorage", code: 21)
            }
            let verified = try AVAudioFile(forReading: tempURL)
            guard verified.length > 0, verified.fileFormat.sampleRate > 0 else {
                throw NSError(domain: "Vokel.AudioStorage", code: 23)
            }
            let probeCount: AVAudioFrameCount = min(4096, AVAudioFrameCount(min(verified.length, 4096)))
            guard let probeBuf = AVAudioPCMBuffer(pcmFormat: verified.processingFormat, frameCapacity: probeCount) else {
                throw NSError(domain: "Vokel.AudioStorage", code: 23)
            }
            try verified.read(into: probeBuf, frameCount: probeCount)
            guard probeBuf.frameLength > 0 else {
                throw NSError(domain: "Vokel.AudioStorage", code: 23)
            }
            let encodedDuration = Double(verified.length) / verified.fileFormat.sampleRate
            let tolerance = max(1.0, sourceDuration * 0.03)
            guard abs(encodedDuration - sourceDuration) <= tolerance else {
                throw NSError(domain: "Vokel.AudioStorage", code: 26)
            }
            verifiedDuration = encodedDuration
        }

        if fm.fileExists(atPath: destURL.path) {
            try fm.removeItem(at: destURL)
        }
        try fm.moveItem(at: tempURL, to: destURL)
        return (filename, verifiedDuration)
    }

    /// Saves 16 kHz mono Float32 samples to an AAC `.m4a` file (~360 KB/min).
    /// When appending to an existing audio file, streams the existing recording in bounded 2 s chunks
    /// so resuming long or high-sample-rate imported dictations never exhausts RAM or overwrites prior audio on error.
    @discardableResult
    static func saveM4A(
        samples: [Float],
        recordID: UUID,
        appendingToExistingFilename existingFilename: String? = nil,
        directory: URL = recordingsDirectory
    ) throws -> String {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let filename = "\(recordID.uuidString).m4a"
        let destURL = directory.appendingPathComponent(filename)
        let tempURL = directory.appendingPathComponent("\(recordID.uuidString).tmp.m4a")
        try? FileManager.default.removeItem(at: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )!

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 48_000
        ]

        do {
            let audioFile = try AVAudioFile(
                forWriting: tempURL,
                settings: outputSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )

            if let existingFilename, !existingFilename.isEmpty {
                let existingURL = directory.appendingPathComponent(existingFilename)
                if FileManager.default.fileExists(atPath: existingURL.path) {
                    try stream16kMonoChunks(from: existingURL, chunkFrames: 32_000) { chunk in
                        guard !chunk.isEmpty,
                              let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(chunk.count)),
                              let base = chunk.baseAddress else {
                            return
                        }
                        buffer.frameLength = AVAudioFrameCount(chunk.count)
                        buffer.floatChannelData![0].update(from: base, count: chunk.count)
                        try audioFile.write(from: buffer)
                    }
                    // Write 250 ms silence separator before appended clip
                    if let gapBuf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: 4000) {
                        gapBuf.frameLength = 4000
                        gapBuf.floatChannelData![0].initialize(repeating: 0, count: 4000)
                        try audioFile.write(from: gapBuf)
                    }
                }
            }

            let chunkFrames = 16_000
            var offset = 0
            while offset < samples.count {
                let count = min(chunkFrames, samples.count - offset)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(count)) else {
                    break
                }
                buffer.frameLength = AVAudioFrameCount(count)
                samples.withUnsafeBufferPointer { ptr in
                    buffer.floatChannelData![0].update(from: ptr.baseAddress! + offset, count: count)
                }
                try audioFile.write(from: buffer)
                offset += count
            }
        }

        if FileManager.default.fileExists(atPath: destURL.path) {
            try FileManager.default.removeItem(at: destURL)
        }
        try FileManager.default.moveItem(at: tempURL, to: destURL)
        return filename
    }

    static func readSamples16kMono(from url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )!
        let frameCount = AVAudioFrameCount(file.length)
        guard frameCount > 0 else { return [] }

        let srcFormat = file.processingFormat
        guard let srcBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: frameCount) else { return [] }
        try file.read(into: srcBuffer)

        if srcFormat.sampleRate == 16_000 && srcFormat.channelCount == 1 && srcFormat.commonFormat == .pcmFormatFloat32,
           let ch = srcBuffer.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: ch, count: Int(srcBuffer.frameLength)))
        }

        guard let converter = AVAudioConverter(from: srcFormat, to: targetFormat) else { return [] }
        let ratio = 16_000.0 / srcFormat.sampleRate
        let outCap = AVAudioFrameCount(Double(srcBuffer.frameLength) * ratio) + 512
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else { return [] }

        var fed = false
        var err: NSError?
        _ = converter.convert(to: outBuffer, error: &err) { _, status in
            if fed {
                status.pointee = .endOfStream
                return nil
            }
            fed = true
            status.pointee = .haveData
            return srcBuffer
        }
        guard let ch = outBuffer.floatChannelData?[0], outBuffer.frameLength > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: ch, count: Int(outBuffer.frameLength)))
    }

    static func deleteFile(named filename: String?, directory: URL = recordingsDirectory) {
        guard let filename, !filename.isEmpty else { return }
        let url = directory.appendingPathComponent(filename)
        try? FileManager.default.removeItem(at: url)
    }

    static func deleteAllFiles(in directory: URL = recordingsDirectory) {
        guard let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return
        }
        for url in items where url.pathExtension.lowercased() == "m4a" || url.pathExtension.lowercased() == "caf" {
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func totalStorageBytes(in directory: URL = recordingsDirectory) -> Int64 {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }
        var total: Int64 = 0
        for url in items where url.pathExtension.lowercased() == "m4a" {
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }
}

/// Full local audio player with play/pause, scrubbing, +/-15 s skip, and marker seek (session off MainActor).
@MainActor
@Observable
final class AudioPlaybackController: NSObject, AVAudioPlayerDelegate {
    private let sessionQueue = DispatchQueue(label: "ca.gth.vokel.playbackSession", qos: .userInitiated)
    private(set) var loadedFilename: String?
    private(set) var isPlaying = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    var onWillStartPlayback: (() -> Void)?
    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var clipEndLimit: TimeInterval?
    private var playbackGeneration: UInt64 = 0

    func isPlaying(_ filename: String?) -> Bool {
        guard let filename else { return false }
        return loadedFilename == filename && isPlaying
    }

    func prepareIfNeeded(filename: String) {
        guard loadedFilename != filename else { return }
        let url = AudioStorage.fileURL(for: filename)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        playbackGeneration &+= 1
        let gen = playbackGeneration
        loadedFilename = filename
        currentTime = 0
        isPlaying = false
        clipEndLimit = nil
        player = nil
        sessionQueue.async { [weak self] in
            guard let audioFile = try? AVAudioFile(forReading: url) else { return }
            let sr = audioFile.fileFormat.sampleRate
            let probedDuration = sr > 0 ? Double(audioFile.length) / sr : 0
            Task { @MainActor [weak self] in
                guard let self, self.playbackGeneration == gen, self.loadedFilename == filename, self.player == nil else { return }
                self.duration = probedDuration
            }
        }
    }

    func togglePlay(filename: String) {
        if loadedFilename == filename, let existing = player {
            if existing.isPlaying {
                existing.pause()
                isPlaying = false
                clipEndLimit = nil
                stopTimer()
            } else {
                clipEndLimit = nil
                resumeExisting(existing)
            }
            return
        }
        play(filename: filename, from: 0)
    }

    func play(filename: String, from offset: TimeInterval) {
        playInternal(filename: filename, from: offset, endLimit: nil)
    }

    /// Plays a bounded preview excerpt (e.g. a 5-second speaker identification sample) and pauses cleanly at `endAt`.
    func playPreviewClip(filename: String, from offset: TimeInterval, endAt: TimeInterval) {
        let clampedLimit = max(max(0, offset) + 0.5, endAt)
        playInternal(filename: filename, from: offset, endLimit: clampedLimit)
    }

    private func playInternal(filename: String, from offset: TimeInterval, endLimit: TimeInterval?) {
        onWillStartPlayback?()
        let clampedOffset = max(0, offset)
        if loadedFilename == filename, let existing = player {
            clipEndLimit = endLimit
            existing.currentTime = min(clampedOffset, max(0, existing.duration - 0.1))
            currentTime = existing.currentTime
            if !existing.isPlaying {
                resumeExisting(existing)
            }
            return
        }

        stop()
        let url = AudioStorage.fileURL(for: filename)
        guard FileManager.default.fileExists(atPath: url.path) else { return }

        playbackGeneration &+= 1
        let gen = playbackGeneration
        loadedFilename = filename
        clipEndLimit = endLimit
        isPlaying = true
        sessionQueue.async { [weak self] in
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .spokenAudio, options: [])
                try session.setActive(true)
                let created = try AVAudioPlayer(contentsOf: url)
                created.prepareToPlay()
                if clampedOffset > 0 && clampedOffset < created.duration {
                    created.currentTime = clampedOffset
                }
                Task { @MainActor [weak self] in
                    guard let self, self.playbackGeneration == gen, self.loadedFilename == filename else {
                        return
                    }
                    created.delegate = self
                    self.duration = created.duration
                    self.currentTime = created.currentTime
                    self.clipEndLimit = endLimit
                    if created.play() {
                        self.player = created
                        self.isPlaying = true
                        self.startTimer()
                    } else {
                        self.stop()
                    }
                }
            } catch {
                Task { @MainActor [weak self] in
                    guard let self, self.playbackGeneration == gen else { return }
                    self.stop()
                }
            }
        }
    }

    func seek(to time: TimeInterval) {
        clipEndLimit = nil
        guard let player else {
            currentTime = min(max(0, time), duration)
            return
        }
        let clamped = min(max(0, time), max(0, player.duration - 0.05))
        player.currentTime = clamped
        currentTime = clamped
    }

    func skip(by delta: TimeInterval) {
        seek(to: currentTime + delta)
    }

    func stop() {
        playbackGeneration &+= 1
        stopTimer()
        clipEndLimit = nil
        player?.delegate = nil
        player?.stop()
        player = nil
        let wasActive = isPlaying || loadedFilename != nil
        loadedFilename = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        if wasActive {
            deactivateSessionAsync()
        }
    }

    private func resumeExisting(_ existing: AVAudioPlayer) {
        onWillStartPlayback?()
        let gen = playbackGeneration
        sessionQueue.async { [weak self] in
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [])
            try? AVAudioSession.sharedInstance().setActive(true)
            Task { @MainActor [weak self] in
                guard let self, self.playbackGeneration == gen, self.player === existing else { return }
                if existing.play() {
                    self.isPlaying = true
                    self.startTimer()
                }
            }
        }
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let p = self.player else { return }
                self.currentTime = p.currentTime
                self.duration = p.duration
                self.isPlaying = p.isPlaying
                if let limit = self.clipEndLimit, p.currentTime >= limit {
                    p.pause()
                    self.clipEndLimit = nil
                    self.isPlaying = false
                    self.stopTimer()
                    self.deactivateSessionAsync()
                }
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func deactivateSessionAsync() {
        sessionQueue.async {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.player === player else { return }
            self.stopTimer()
            self.clipEndLimit = nil
            self.isPlaying = false
            self.currentTime = 0
            self.deactivateSessionAsync()
        }
    }
}
