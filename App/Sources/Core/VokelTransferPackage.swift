import AVFoundation
import CryptoKit
import Foundation
import NaturalLanguage
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// Self-contained Vokel cross-device transfer package (`.vokel`).
    static let vokelPackage = UTType(exportedAs: "ca.gth.vokel.package", conformingTo: .data)
    static let vokelMarkdown = UTType(filenameExtension: "md") ?? .plainText
}

enum VokelTransferError: LocalizedError, Equatable {
    case unreadableFile
    case invalidMagic
    case unsupportedVersion(Int)
    case manifestTooLarge
    case audioTooLarge
    case corruptStructure
    case checksumMismatch
    case unsupportedAudioFormat
    case unreadableAudio
    case missingSourceAudio
    case emptyPackage
    case transcriptTooLarge
    case unreadableTranscript
    case transcriptionUnavailableDuringRecording
    case storageWriteFailed(String)

    /// True when the file itself is deterministically invalid and retrying will never succeed.
    var isDeterministicFormatRejection: Bool {
        switch self {
        case .invalidMagic, .unsupportedVersion, .manifestTooLarge, .audioTooLarge,
             .corruptStructure, .checksumMismatch, .unsupportedAudioFormat,
             .unreadableAudio, .emptyPackage, .transcriptTooLarge, .unreadableTranscript:
            return true
        case .unreadableFile, .missingSourceAudio, .transcriptionUnavailableDuringRecording, .storageWriteFailed:
            return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .unreadableFile:
            return L10n.tr("transfer.error.unreadable_file")
        case .invalidMagic, .corruptStructure:
            return L10n.tr("transfer.error.invalid_package")
        case .unsupportedVersion(let version):
            return L10n.tr("transfer.error.unsupported_version", version)
        case .manifestTooLarge, .audioTooLarge, .transcriptTooLarge:
            return L10n.tr("transfer.error.file_too_large")
        case .checksumMismatch:
            return L10n.tr("transfer.error.checksum_mismatch")
        case .unsupportedAudioFormat, .unreadableAudio:
            return L10n.tr("transfer.error.invalid_audio")
        case .missingSourceAudio:
            return L10n.tr("transfer.error.missing_source_audio")
        case .emptyPackage:
            return L10n.tr("transfer.error.empty_package")
        case .unreadableTranscript:
            return L10n.tr("transfer.error.unreadable_transcript")
        case .transcriptionUnavailableDuringRecording:
            return L10n.tr("transfer.error.recording_active")
        case .storageWriteFailed(let detail):
            return L10n.tr("transfer.error.storage_failed", detail)
        }
    }
}

/// Serializable record payload embedded in a `.vokel` transfer package.
/// Excludes local filesystem paths and transient error strings; the receiver assigns a fresh UUID and audio path.
struct VokelTransferredRecord: Codable, Equatable, Sendable {
    let sourceRecordID: UUID
    let createdAt: Date
    let kind: RecordingKind
    let title: String?
    let text: String
    let languageCode: String
    let engineUsed: String
    let audioDurationSeconds: Double
    let processingSeconds: Double
    let translatedText: String?
    let targetLanguageCode: String?
    let markers: [MeetingMarker]?
    let segments: [MeetingSegment]?
    let meetingReport: MeetingReport?
    let reportStatus: MeetingReportStatus?
    let reportCoverage: MeetingReportCoverage?
    let participants: [String]?
    let meetingVocabulary: [String]?
    let speakerProfiles: [MeetingSpeakerProfile]?
    let reportTemplate: MeetingReportTemplate?

    init(from record: DictationRecord) {
        self.sourceRecordID = record.id
        self.createdAt = record.createdAt
        self.kind = record.kind
        self.title = record.title
        self.text = record.text
        self.languageCode = record.languageCode
        self.engineUsed = record.engineUsed
        self.audioDurationSeconds = record.audioDurationSeconds
        self.processingSeconds = record.processingSeconds
        self.translatedText = record.translatedText
        self.targetLanguageCode = record.targetLanguageCode
        self.markers = record.markers
        self.segments = record.segments
        self.meetingReport = record.meetingReport
        if record.meetingReport != nil {
            let isPartial = record.reportStatus == .partial || record.reportCoverage?.isPartial == true
            self.reportStatus = isPartial ? .partial : .ready
        } else {
            self.reportStatus = MeetingReportStatus.none
        }
        self.reportCoverage = record.meetingReport != nil ? record.reportCoverage : nil
        self.participants = record.participants
        self.meetingVocabulary = record.meetingVocabulary
        self.speakerProfiles = record.speakerProfiles
        self.reportTemplate = record.reportTemplate
    }
}

struct VokelTransferManifest: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let exportedAt: Date
    let record: VokelTransferredRecord
    let audioFileExtension: String?
    let audioByteCount: UInt64
    let audioSHA256: String?
}

struct ParsedImportedTranscript: Equatable, Sendable {
    let titleSuggestion: String?
    let text: String
    let segments: [MeetingSegment]?
    let markers: [MeetingMarker]?
}

/// Self-contained, streaming-safe cross-device `.vokel` package codec and external transcript/audio importer.
///
/// Binary layout (version 1):
/// - Bytes `0..<8`            : ASCII magic `"VOKELPK1"`
/// - Bytes `8..<12`           : Big-endian `UInt32` manifest JSON length (`1 ... 10 MiB`)
/// - Bytes `12..<(12+len)`    : UTF-8 `VokelTransferManifest` JSON
/// - Bytes `(12+len)..<EOF`   : Optional raw audio bytes verified against `audioByteCount` & `audioSHA256`
enum VokelTransferService {
    static let magicBytes: [UInt8] = Array("VOKELPK1".utf8)
    static let headerSize = 12
    static let currentSchemaVersion = 1
    static let maxManifestBytes: UInt64 = 10 * 1024 * 1024
    static let maxAudioBytes: UInt64 = AudioStorage.maxImportAudioBytes
    static let maxTranscriptBytes: UInt64 = 10 * 1024 * 1024
    static let maxDurationSeconds: Double = AudioStorage.maxImportDurationSeconds
    static let maxTimestampSeconds: Double = 7 * 86_400
    static let maxSegmentsCount = 50_000
    static let maxMarkersCount = 5_000
    static let maxReportListItems = 500
    static let maxTextCharacters = 2_000_000
    static let maxTitleCharacters = 500
    static let streamChunkSize = 65_536
    static let maxRetainedExports = 20
    static let allowedAudioExtensions: Set<String> = ["m4a", "mp3", "wav", "caf", "aac", "aiff", "aif"]

    static var exportsTemporaryRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("VokelExports", isDirectory: true)
    }

    static var importStagingTemporaryRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("VokelImportStaging", isDirectory: true)
    }

    /// Generates a POSIX-safe `.vokel` filename bounded to <= 100 UTF-8 stem bytes and stripped of control characters.
    static func suggestedFilename(for record: DictationRecord) -> String {
        let disallowed = CharacterSet(charactersIn: "/:\\?%*|\"<>").union(.controlCharacters)
        let cleaned = record.displayTitle
            .components(separatedBy: disallowed)
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var stem = ""
        var utf8Bytes = 0
        for ch in cleaned {
            let len = ch.utf8.count
            if utf8Bytes + len > 100 { break }
            stem.append(ch)
            utf8Bytes += len
        }
        stem = stem.trimmingCharacters(in: CharacterSet(charactersIn: ".- "))
        if stem.isEmpty { stem = "Vokel" }
        return "\(stem).vokel"
    }

    /// Sweeps stale temporary `.vokel` exports (older than `maxAgeSeconds` or above `maxRetainedExports`),
    /// abandoned import staging files, and orphaned `.payload.*` / `.import.tmp.m4a` files in `Recordings/`.
    static func cleanupStaleTemporaryFiles(
        maxExportAgeSeconds: TimeInterval = 24 * 3600,
        recordingsDirectory: URL = AudioStorage.recordingsDirectory,
        cleanupStaging: Bool = true
    ) {
        let fm = FileManager.default

        // 1. Prune stale export directories while preserving recent active shares
        if let items = try? fm.contentsOfDirectory(
            at: exportsTemporaryRoot,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            let cutoff = Date().addingTimeInterval(-maxExportAgeSeconds)
            let dated: [(url: URL, date: Date)] = items.map { item in
                let d = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return (item, d)
            }.sorted { $0.date > $1.date }

            for (index, entry) in dated.enumerated() {
                if entry.date < cutoff || index >= maxRetainedExports {
                    try? fm.removeItem(at: entry.url)
                }
            }
        }

        // 2. Clean abandoned audio staging copies on app startup
        if cleanupStaging,
           let staged = try? fm.contentsOfDirectory(at: importStagingTemporaryRoot, includingPropertiesForKeys: nil) {
            for item in staged {
                try? fm.removeItem(at: item)
            }
        }

        // 3. Clean interrupted .payload.* or .import.tmp.m4a artifacts in Recordings/
        if let recItems = try? fm.contentsOfDirectory(at: recordingsDirectory, includingPropertiesForKeys: nil) {
            for item in recItems {
                let name = item.lastPathComponent
                if name.contains(".payload.") || name.hasSuffix(".import.tmp.m4a") {
                    try? fm.removeItem(at: item)
                }
            }
        }
    }

    // MARK: - Export (.vokel)

    /// Writes a self-contained `.vokel` package (metadata + transcript + timed segments + markers + audio)
    /// using a single open file descriptor for hashing + streaming copy inside `autoreleasepool`.
    static func exportPackage(
        for record: DictationRecord,
        recordingsDirectory: URL = AudioStorage.recordingsDirectory,
        destinationURL: URL? = nil
    ) throws -> URL {
        cleanupStaleTemporaryFiles(recordingsDirectory: recordingsDirectory, cleanupStaging: false)
        let fm = FileManager.default

        var audioReader: FileHandle? = nil
        defer { try? audioReader?.close() }

        var audioByteCount: UInt64 = 0
        var audioSHA256: String? = nil
        var audioExt: String? = nil

        if let filename = record.audioFilename, !filename.isEmpty {
            // Strict local filename confinement (no path separators, traversal, or symlinks).
            let safeName = (filename as NSString).lastPathComponent
            guard safeName == filename, !filename.contains("/"), !filename.contains("..") else {
                throw VokelTransferError.missingSourceAudio
            }
            let candidate = AudioStorage.fileURL(for: filename, directory: recordingsDirectory)
            guard fm.fileExists(atPath: candidate.path),
                  let vals = try? candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  vals.isRegularFile == true,
                  vals.isSymbolicLink != true else {
                throw VokelTransferError.missingSourceAudio
            }

            let handle: FileHandle
            do {
                handle = try FileHandle(forReadingFrom: candidate)
            } catch {
                throw VokelTransferError.missingSourceAudio
            }
            audioReader = handle

            let (bytes, digest) = try computeSizeAndSHA256(from: handle, maxBytes: maxAudioBytes)
            guard bytes > 0 else {
                throw VokelTransferError.missingSourceAudio
            }
            try handle.seek(toOffset: 0)
            audioByteCount = bytes
            audioSHA256 = digest
            let ext = candidate.pathExtension.lowercased()
            audioExt = allowedAudioExtensions.contains(ext) ? ext : "m4a"
        }

        let manifest = VokelTransferManifest(
            schemaVersion: currentSchemaVersion,
            exportedAt: Date(),
            record: VokelTransferredRecord(from: record),
            audioFileExtension: audioExt,
            audioByteCount: audioByteCount,
            audioSHA256: audioSHA256
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let manifestData = try encoder.encode(manifest)
        guard UInt64(manifestData.count) > 0, UInt64(manifestData.count) <= maxManifestBytes else {
            throw VokelTransferError.manifestTooLarge
        }

        let targetURL: URL
        if let destinationURL {
            try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            targetURL = destinationURL
        } else {
            let exportSubdir = exportsTemporaryRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: exportSubdir, withIntermediateDirectories: true)
            targetURL = exportSubdir.appendingPathComponent(suggestedFilename(for: record))
        }

        let stagingURL = targetURL.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).tmp.vokel")
        try? fm.removeItem(at: stagingURL)
        defer { try? fm.removeItem(at: stagingURL) }

        fm.createFile(atPath: stagingURL.path, contents: nil)
        let writer = try FileHandle(forWritingTo: stagingURL)
        var writerClosed = false
        defer {
            if !writerClosed { try? writer.close() }
        }

        // Write 8-byte magic + 4-byte big-endian manifest length + manifest JSON
        var lengthBE = UInt32(manifestData.count).bigEndian
        var header = Data(magicBytes)
        withUnsafeBytes(of: &lengthBE) { header.append(contentsOf: $0) }
        try writer.write(contentsOf: header)
        try writer.write(contentsOf: manifestData)

        // Stream audio payload from the exact same open handle
        if let handle = audioReader, audioByteCount > 0 {
            var remaining = audioByteCount
            while remaining > 0 {
                try autoreleasepool {
                    let toRead = Int(min(UInt64(streamChunkSize), remaining))
                    let chunk = try handle.read(upToCount: toRead) ?? Data()
                    if chunk.isEmpty {
                        throw VokelTransferError.corruptStructure
                    }
                    try writer.write(contentsOf: chunk)
                    remaining -= UInt64(chunk.count)
                }
            }
        }

        try writer.synchronize()
        try writer.close()
        writerClosed = true

        if fm.fileExists(atPath: targetURL.path) {
            try fm.removeItem(at: targetURL)
        }
        try fm.moveItem(at: stagingURL, to: targetURL)
        return targetURL
    }

    // MARK: - Import (.vokel)

    /// Validates, extracts, and imports a `.vokel` package into `recordingsDirectory`, returning a sanitized
    /// `DictationRecord` with a fresh UUID ready to append to `HistoryStore`.
    /// Rejects unbounded durations, oversized collections, and corrupt payloads with zero orphaned audio files.
    static func extractPackage(
        from packageURL: URL,
        recordingsDirectory: URL = AudioStorage.recordingsDirectory
    ) throws -> DictationRecord {
        let accessed = packageURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { packageURL.stopAccessingSecurityScopedResource() }
        }

        let fm = FileManager.default
        guard let values = try? packageURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true,
              values.isSymbolicLink != true else {
            throw VokelTransferError.unreadableFile
        }
        let rawSize: Int? = values.fileSize ?? (try? fm.attributesOfItem(atPath: packageURL.path)[.size] as? NSNumber)?.intValue
        guard let rawSize, rawSize >= headerSize else {
            throw VokelTransferError.unreadableFile
        }
        let totalFileSize = UInt64(rawSize)

        let reader: FileHandle
        do {
            reader = try FileHandle(forReadingFrom: packageURL)
        } catch {
            throw VokelTransferError.unreadableFile
        }
        defer { try? reader.close() }

        guard let header = try reader.read(upToCount: headerSize), header.count == headerSize else {
            throw VokelTransferError.corruptStructure
        }
        guard Array(header.prefix(8)) == magicBytes else {
            throw VokelTransferError.invalidMagic
        }

        let manifestLength: UInt32 = header.subdata(in: 8..<12).withUnsafeBytes { raw in
            UInt32(bigEndian: raw.loadUnaligned(as: UInt32.self))
        }
        guard manifestLength > 0 else {
            throw VokelTransferError.corruptStructure
        }
        guard UInt64(manifestLength) <= maxManifestBytes else {
            throw VokelTransferError.manifestTooLarge
        }
        guard UInt64(headerSize) + UInt64(manifestLength) <= totalFileSize else {
            throw VokelTransferError.corruptStructure
        }

        guard let manifestData = try reader.read(upToCount: Int(manifestLength)),
              manifestData.count == Int(manifestLength) else {
            throw VokelTransferError.corruptStructure
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest: VokelTransferManifest
        do {
            manifest = try decoder.decode(VokelTransferManifest.self, from: manifestData)
        } catch {
            throw VokelTransferError.corruptStructure
        }

        guard manifest.schemaVersion >= 1 && manifest.schemaVersion <= currentSchemaVersion else {
            throw VokelTransferError.unsupportedVersion(manifest.schemaVersion)
        }
        guard manifest.audioByteCount <= maxAudioBytes else {
            throw VokelTransferError.audioTooLarge
        }

        let expectedTotal = UInt64(headerSize) + UInt64(manifestLength) + manifest.audioByteCount
        guard expectedTotal == totalFileSize else {
            throw VokelTransferError.corruptStructure
        }

        // Validate manifest bounds BEFORE copying/decoding any audio payload.
        let src = manifest.record
        guard src.text.count <= maxTextCharacters,
              (src.translatedText?.count ?? 0) <= maxTextCharacters,
              (src.title?.count ?? 0) <= maxTitleCharacters else {
            throw VokelTransferError.manifestTooLarge
        }
        if let segs = src.segments, segs.count > maxSegmentsCount {
            throw VokelTransferError.manifestTooLarge
        }
        if let marks = src.markers, marks.count > maxMarkersCount {
            throw VokelTransferError.manifestTooLarge
        }
        if let report = src.meetingReport {
            guard report.executiveSummary.count <= maxTextCharacters,
                  report.keyPoints.count <= maxReportListItems,
                  report.decisions.count <= maxReportListItems,
                  report.actions.count <= maxReportListItems,
                  (report.recommendations?.count ?? 0) <= maxReportListItems,
                  (report.participantsSummary?.count ?? 0) <= 50 else {
                throw VokelTransferError.manifestTooLarge
            }
        }
        if let cov = src.reportCoverage {
            guard cov.processedBlocks >= 0,
                  cov.skippedBlocks >= 0,
                  cov.totalBlocks >= cov.processedBlocks else {
                throw VokelTransferError.corruptStructure
            }
        }

        guard src.audioDurationSeconds.isFinite,
              src.audioDurationSeconds >= 0,
              src.audioDurationSeconds <= maxTimestampSeconds else {
            throw VokelTransferError.corruptStructure
        }
        let sanitizedProcessing = src.processingSeconds.isFinite
            ? min(max(0, src.processingSeconds), maxTimestampSeconds)
            : 0

        let sanitizedSegments: [MeetingSegment]? = try {
            guard let segs = src.segments, !segs.isEmpty else { return nil }
            var out: [MeetingSegment] = []
            out.reserveCapacity(segs.count)
            for seg in segs {
                guard seg.timestamp.isFinite, seg.timestamp >= 0, seg.timestamp <= maxTimestampSeconds else {
                    throw VokelTransferError.corruptStructure
                }
                let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let lang = seg.languageCode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let endTS: TimeInterval? = try {
                    guard let e = seg.endTimestamp else { return nil }
                    guard e.isFinite, e >= 0, e <= maxTimestampSeconds else {
                        throw VokelTransferError.corruptStructure
                    }
                    return max(seg.timestamp, e)
                }()
                let speakerID = seg.speakerID?.trimmingCharacters(in: .whitespacesAndNewlines)
                let speakerName = seg.speakerName?.trimmingCharacters(in: .whitespacesAndNewlines)
                out.append(MeetingSegment(
                    timestamp: seg.timestamp,
                    endTimestamp: endTS,
                    text: text,
                    languageCode: lang.flatMap { $0.isEmpty ? nil : $0 },
                    kind: seg.kind,
                    speakerID: speakerID.flatMap { $0.isEmpty ? nil : String($0.prefix(32)) },
                    speakerName: speakerName.flatMap { $0.isEmpty ? nil : String($0.prefix(80)) }
                ))
            }
            return out.isEmpty ? nil : out
        }()

        let sanitizedMarkers: [MeetingMarker]? = try {
            guard let marks = src.markers, !marks.isEmpty else { return nil }
            var out: [MeetingMarker] = []
            out.reserveCapacity(marks.count)
            for marker in marks {
                guard marker.timestamp.isFinite, marker.timestamp >= 0, marker.timestamp <= maxTimestampSeconds else {
                    throw VokelTransferError.corruptStructure
                }
                let label = marker.label.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !label.isEmpty else { continue }
                out.append(MeetingMarker(timestamp: marker.timestamp, label: label))
            }
            return out.isEmpty ? nil : out
        }()

        let cleanedText = src.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanedText.isEmpty && manifest.audioByteCount == 0 {
            throw VokelTransferError.emptyPackage
        }

        let newID = UUID()
        var importedAudioFilename: String? = nil
        var probedDuration: Double? = nil

        if manifest.audioByteCount > 0 {
            guard let expectedSHA = manifest.audioSHA256?.lowercased(),
                  expectedSHA.count == 64 else {
                throw VokelTransferError.corruptStructure
            }
            let ext = (manifest.audioFileExtension ?? "m4a").lowercased()
            guard allowedAudioExtensions.contains(ext) else {
                throw VokelTransferError.unsupportedAudioFormat
            }

            try fm.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
            let rawPayloadURL = recordingsDirectory.appendingPathComponent(".\(newID.uuidString).payload.\(ext)")
            try? fm.removeItem(at: rawPayloadURL)
            defer { try? fm.removeItem(at: rawPayloadURL) }

            fm.createFile(atPath: rawPayloadURL.path, contents: nil)
            let payloadWriter = try FileHandle(forWritingTo: rawPayloadURL)
            var payloadClosed = false
            defer {
                if !payloadClosed { try? payloadWriter.close() }
            }

            var hasher = SHA256()
            var remaining = manifest.audioByteCount
            while remaining > 0 {
                try Task.checkCancellation()
                try autoreleasepool {
                    let toRead = Int(min(UInt64(streamChunkSize), remaining))
                    let chunk = try reader.read(upToCount: toRead) ?? Data()
                    if chunk.isEmpty {
                        throw VokelTransferError.corruptStructure
                    }
                    hasher.update(data: chunk)
                    try payloadWriter.write(contentsOf: chunk)
                    remaining -= UInt64(chunk.count)
                }
            }
            try payloadWriter.synchronize()
            try payloadWriter.close()
            payloadClosed = true

            let actualSHA = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard actualSHA == expectedSHA else {
                throw VokelTransferError.checksumMismatch
            }

            do {
                let imported = try AudioStorage.importAudioFile(
                    from: rawPayloadURL,
                    recordID: newID,
                    directory: recordingsDirectory,
                    maxBytes: maxAudioBytes,
                    maxDurationSeconds: maxDurationSeconds
                )
                importedAudioFilename = imported.filename
                probedDuration = imported.durationSeconds
            } catch let err as NSError where Self.isStorageOrDiskError(err) {
                AudioStorage.deleteFile(named: "\(newID.uuidString).m4a", directory: recordingsDirectory)
                throw VokelTransferError.storageWriteFailed(err.localizedDescription)
            } catch {
                AudioStorage.deleteFile(named: "\(newID.uuidString).m4a", directory: recordingsDirectory)
                throw VokelTransferError.unreadableAudio
            }
        } else if manifest.audioSHA256 != nil {
            throw VokelTransferError.corruptStructure
        }

        let sanitizedTitle = src.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = (sanitizedTitle?.isEmpty == true) ? nil : sanitizedTitle

        let sanitizedLanguage: String = {
            let trimmed = src.languageCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !trimmed.isEmpty && trimmed.count <= 16 && trimmed != "auto" {
                return trimmed
            }
            return "fr"
        }()

        let sanitizedTargetLang: String? = {
            guard let target = src.targetLanguageCode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !target.isEmpty, target.count <= 16 else { return nil }
            return target
        }()

        let sanitizedTranslated: String? = {
            guard let translated = src.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !translated.isEmpty else { return nil }
            return translated
        }()

        let finalDuration = min(probedDuration ?? src.audioDurationSeconds, maxTimestampSeconds)
        let cleaned = src.meetingReport.map { rawReport -> MeetingReport in
            let safeSummary = String(rawReport.executiveSummary.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxTextCharacters))
            let safePoints = rawReport.keyPoints.prefix(maxReportListItems)
                .map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2_000)) }
                .filter { !$0.isEmpty }
            let safeDecisions = rawReport.decisions.prefix(maxReportListItems)
                .map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2_000)) }
                .filter { !$0.isEmpty }
            let safeRecommendations: [String]? = rawReport.recommendations.flatMap { recs in
                let items = recs.prefix(maxReportListItems)
                    .map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2_000)) }
                    .filter { !$0.isEmpty }
                return items.isEmpty ? nil : items
            }
            var seenActionIDs = Set<UUID>()
            let safeActions = rawReport.actions.prefix(maxReportListItems).compactMap { act -> MeetingAction? in
                let task = String(act.task.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1_000))
                guard !task.isEmpty else { return nil }
                let owner = act.owner.flatMap { s -> String? in
                    let t = String(s.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
                    return t.isEmpty ? nil : t
                }
                let due = act.dueDate.flatMap { s -> String? in
                    let t = String(s.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
                    return t.isEmpty ? nil : t
                }
                let quote = act.evidenceQuote.flatMap { s -> String? in
                    let t = String(s.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
                    return t.isEmpty ? nil : t
                }
                let ts: TimeInterval? = act.timestamp.flatMap { v in
                    (v.isFinite && v >= 0 && v <= maxTimestampSeconds) ? v : nil
                }
                let uniqueID = seenActionIDs.insert(act.id).inserted ? act.id : UUID()
                return MeetingAction(
                    id: uniqueID,
                    task: task,
                    owner: owner,
                    dueDate: due,
                    isCompleted: act.isCompleted,
                    evidenceQuote: quote,
                    timestamp: ts
                )
            }
            let safeParticipantsSummary: [ParticipantSummary]? = rawReport.participantsSummary.flatMap { list in
                let items = list.prefix(50).compactMap { p -> ParticipantSummary? in
                    let name = String(p.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
                    guard !name.isEmpty else { return nil }
                    let summary = String(p.summary.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4_000))
                    let ach = p.achievements.prefix(50).map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1_000)) }.filter { !$0.isEmpty }
                    let obj = p.objectives.prefix(50).map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1_000)) }.filter { !$0.isEmpty }
                    let com = p.commitments.prefix(50).map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1_000)) }.filter { !$0.isEmpty }
                    return ParticipantSummary(
                        id: p.id,
                        name: name,
                        isConfirmed: p.isConfirmed,
                        summary: summary,
                        achievements: ach,
                        objectives: obj,
                        commitments: com
                    )
                }
                return items.isEmpty ? nil : items
            }
            let safeDiag = rawReport.diagnostics.map { d in
                MeetingReportDiagnostics(
                    extractedBlocks: max(0, d.extractedBlocks),
                    skippedBlocks: max(0, d.skippedBlocks),
                    extractedFacts: max(0, d.extractedFacts),
                    retainedFacts: max(0, d.retainedFacts),
                    detectedSpeakers: max(0, d.detectedSpeakers),
                    usedDiarization: d.usedDiarization,
                    deterministicFallbacks: max(0, d.deterministicFallbacks)
                )
            }
            return MeetingReport(
                executiveSummary: safeSummary,
                keyPoints: safePoints,
                decisions: safeDecisions,
                actions: safeActions,
                generatedAt: rawReport.generatedAt,
                participantsSummary: safeParticipantsSummary,
                recommendations: safeRecommendations,
                templateUsed: rawReport.templateUsed,
                diagnostics: safeDiag
            )
        }
        let finalReport = cleaned
        let finalReportStatus: MeetingReportStatus = {
            guard finalReport != nil else { return MeetingReportStatus.none }
            return (src.reportStatus == .partial || src.reportCoverage?.isPartial == true) ? .partial : .ready
        }()

        let sanitizedParticipants: [String]? = {
            guard let list = src.participants, !list.isEmpty else { return nil }
            var seen = Set<String>()
            var cleaned: [String] = []
            for raw in list {
                let item = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
                guard !item.isEmpty else { continue }
                let key = item.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                if seen.insert(key).inserted {
                    cleaned.append(item)
                    if cleaned.count >= 50 { break }
                }
            }
            return cleaned.isEmpty ? nil : cleaned
        }()

        let sanitizedMeetingVocab: [String]? = {
            guard let list = src.meetingVocabulary, !list.isEmpty else { return nil }
            var seen = Set<String>()
            var cleaned: [String] = []
            for raw in list {
                let item = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
                guard !item.isEmpty else { continue }
                let key = item.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                if seen.insert(key).inserted {
                    cleaned.append(item)
                    if cleaned.count >= 100 { break }
                }
            }
            return cleaned.isEmpty ? nil : cleaned
        }()

        let sanitizedSpeakerProfiles: [MeetingSpeakerProfile]? = {
            guard let list = src.speakerProfiles, !list.isEmpty else { return nil }
            var seenIDs = Set<String>()
            var cleaned: [MeetingSpeakerProfile] = []
            for profile in list {
                let pid = String(profile.id.trimmingCharacters(in: .whitespacesAndNewlines).prefix(32))
                guard !pid.isEmpty,
                      seenIDs.insert(pid).inserted,
                      profile.speakingSeconds.isFinite, profile.speakingSeconds >= 0,
                      profile.sampleStartSeconds.isFinite, profile.sampleStartSeconds >= 0,
                      profile.sampleEndSeconds.isFinite, profile.sampleEndSeconds >= 0 else { continue }
                let name = profile.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
                let safeStart = min(profile.sampleStartSeconds, maxTimestampSeconds)
                let safeEnd = min(max(safeStart, profile.sampleEndSeconds), safeStart + 5.0, maxTimestampSeconds)
                cleaned.append(MeetingSpeakerProfile(
                    id: pid,
                    displayName: name.flatMap { $0.isEmpty ? nil : String($0.prefix(80)) },
                    speakingSeconds: min(profile.speakingSeconds, maxTimestampSeconds),
                    sampleStartSeconds: safeStart,
                    sampleEndSeconds: safeEnd,
                    turnCount: max(0, profile.turnCount)
                ))
                if cleaned.count >= 50 { break }
            }
            return cleaned.isEmpty ? nil : cleaned
        }()

        return DictationRecord(
            id: newID,
            createdAt: src.createdAt,
            kind: src.kind,
            title: finalTitle,
            text: cleanedText,
            languageCode: sanitizedLanguage,
            engineUsed: src.engineUsed.isEmpty ? SpeechEngineChoice.tinyASR.rawValue : src.engineUsed,
            audioDurationSeconds: finalDuration,
            processingSeconds: sanitizedProcessing,
            translatedText: sanitizedTranslated,
            targetLanguageCode: sanitizedTranslated != nil ? sanitizedTargetLang : nil,
            audioFilename: importedAudioFilename,
            markers: sanitizedMarkers,
            segments: sanitizedSegments,
            meetingReport: finalReport,
            reportStatus: finalReportStatus,
            reportError: nil,
            reportCoverage: finalReport != nil ? src.reportCoverage : nil,
            participants: sanitizedParticipants,
            meetingVocabulary: sanitizedMeetingVocab,
            speakerProfiles: sanitizedSpeakerProfiles,
            reportTemplate: src.reportTemplate
        )
    }

    // MARK: - Standalone Transcript Reading, Language Detection & Parsing (.txt / .md)

    /// Reads a `.txt`/`.md` transcript file in bounded 64 KB chunks enforcing `maxTranscriptBytes` strictly,
    /// even when the OS cannot report a pre-read file size. Detects UTF-8/UTF-16 BOMs and falls back cleanly
    /// to Windows-1252 / ISO Latin-1 without misinterpreting arbitrary bytes as UTF-16.
    static func readTranscriptFile(at url: URL) throws -> String {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }

        let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard vals?.isRegularFile == true, vals?.isSymbolicLink != true else {
            throw VokelTransferError.unreadableTranscript
        }
        if let size = vals?.fileSize, UInt64(max(0, size)) > maxTranscriptBytes {
            throw VokelTransferError.transcriptTooLarge
        }

        let reader: FileHandle
        do {
            reader = try FileHandle(forReadingFrom: url)
        } catch {
            throw VokelTransferError.unreadableTranscript
        }
        defer { try? reader.close() }

        var data = Data()
        while true {
            let done: Bool = try autoreleasepool {
                let chunk = try reader.read(upToCount: streamChunkSize) ?? Data()
                if chunk.isEmpty { return true }
                if UInt64(data.count) + UInt64(chunk.count) > maxTranscriptBytes {
                    throw VokelTransferError.transcriptTooLarge
                }
                data.append(chunk)
                return false
            }
            if done { break }
        }

        return try decodeTextData(data)
    }

    static func decodeTextData(_ data: Data) throws -> String {
        // Explicit UTF-16 BOM check (0xFE 0xFF or 0xFF 0xFE) before falling back to 8-bit encodings.
        if data.count >= 2 {
            let b0 = data[data.startIndex]
            let b1 = data[data.startIndex + 1]
            if (b0 == 0xFE && b1 == 0xFF) || (b0 == 0xFF && b1 == 0xFE) {
                if let utf16 = String(data: data, encoding: .utf16) {
                    return stripLeadingBOM(utf16)
                }
            }
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return stripLeadingBOM(utf8)
        }
        if let cp1252 = String(data: data, encoding: .windowsCP1252) {
            return stripLeadingBOM(cp1252)
        }
        if let latin1 = String(data: data, encoding: .isoLatin1) {
            return stripLeadingBOM(latin1)
        }
        throw VokelTransferError.unreadableTranscript
    }

    private static func stripLeadingBOM(_ text: String) -> String {
        if text.hasPrefix("\u{FEFF}") {
            return String(text.dropFirst())
        }
        return text
    }

    /// Detects the dominant supported Vokel language (`fr`, `en`, `es`, `de`, `it`, `pt`) of an imported transcript.
    static func detectTranscriptLanguage(for text: String) -> String? {
        let sample = String(text.prefix(4000)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard sample.count >= 12 else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        guard let dominant = recognizer.dominantLanguage else { return nil }
        let code = dominant.rawValue.prefix(2).lowercased()
        let supported: Set<String> = ["fr", "en", "es", "de", "it", "pt"]
        return supported.contains(code) ? code : nil
    }

    /// Parses plain text or Markdown transcripts, preserving ALL user content (including any preamble
    /// before the first timestamp) while extracting optional timestamped segments and Vokel Markdown structure.
    static func parseTranscriptText(_ raw: String, fallbackTitle: String? = nil) throws -> ParsedImportedTranscript {
        let cleaned = stripLeadingBOM(raw)
        guard cleaned.utf8.count <= Int(maxTranscriptBytes) else {
            throw VokelTransferError.transcriptTooLarge
        }

        let normalized = cleaned
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !normalized.isEmpty else {
            return ParsedImportedTranscript(titleSuggestion: fallbackTitle, text: "", segments: nil, markers: nil)
        }

        var titleSuggestion = fallbackTitle
        var bodyToInspect = normalized
        var parsedMarkers: [MeetingMarker]? = nil

        // Recognize Vokel's own Markdown export format strictly across all 6 languages:
        // requires "# Title", >= 2 metadata bullets ("- **Date/Duration/Language**:"), and a known "## Transcript" heading.
        let lines = normalized.components(separatedBy: "\n")
        if let first = lines.first, first.hasPrefix("# ") {
            let candidateTitle = String(first.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidateTitle.isEmpty {
                titleSuggestion = String(candidateTitle.prefix(maxTitleCharacters))
            }

            let metadataLabels: Set<String> = [
                "date", "datum", "fecha", "data",
                "duration", "dauer", "duración", "durée", "durata", "duração",
                "language", "sprache", "idioma", "langue", "lingua"
            ]
            let metaMatches = lines.prefix(12).filter { line in
                guard line.hasPrefix("- **") else { return false }
                let afterPrefix = line.index(line.startIndex, offsetBy: 4)
                guard let closeRange = line.range(of: "**:", range: afterPrefix..<line.endIndex) else { return false }
                let label = String(line[afterPrefix..<closeRange.lowerBound])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                return metadataLabels.contains(label)
            }.count

            let transcriptHeadings: Set<String> = [
                "transcript", "transcription", "transcripción", "transkription", "transkript", "trascrizione", "transcrição"
            ]
            let markerHeadings: Set<String> = [
                "markers", "repères", "marcas", "markierungen", "segnalibri", "marcadores"
            ]

            if metaMatches >= 2,
               let headingIdx = lines.firstIndex(where: { line in
                   guard line.hasPrefix("## ") else { return false }
                   let heading = String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                   return transcriptHeadings.contains(heading)
               }) {
                let afterHeading = lines.dropFirst(headingIdx + 1)
                    .prefix(while: { !$0.hasPrefix("## ") })
                    .joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let hasAdditionalUnrecognizedSections = lines.dropFirst(headingIdx + 1).contains { $0.hasPrefix("## ") }
                if !afterHeading.isEmpty && !hasAdditionalUnrecognizedSections {
                    bodyToInspect = afterHeading

                    if let markerIdx = lines.firstIndex(where: { line in
                        guard line.hasPrefix("## ") else { return false }
                        let heading = String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        return markerHeadings.contains(heading)
                    }) {
                        let markerLines = lines.dropFirst(markerIdx + 1).prefix(while: { !$0.hasPrefix("## ") })
                        parsedMarkers = extractVokelMarkdownMarkers(from: Array(markerLines))
                    }
                }
            }
        }

        // Detect timestamped segments like "**[01:23 · FR]** Hello" or "[00:15] Bonjour".
        if let parsedSegments = try extractTimestampedSegments(from: bodyToInspect) {
            let cleanText = parsedSegments.map(\.text).joined(separator: "\n\n")
            return ParsedImportedTranscript(
                titleSuggestion: titleSuggestion,
                text: cleanText,
                segments: parsedSegments,
                markers: parsedMarkers
            )
        }

        return ParsedImportedTranscript(
            titleSuggestion: titleSuggestion,
            text: bodyToInspect,
            segments: nil,
            markers: parsedMarkers
        )
    }

    private static func extractVokelMarkdownMarkers(from lines: [String]) -> [MeetingMarker]? {
        let pattern = #"^\s*-\s*`(\d{1,2}:\d{2}(?::\d{2})?)`\s+(.+)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        var out: [MeetingMarker] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let nsRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if let match = regex.firstMatch(in: trimmed, range: nsRange),
               let clockRange = Range(match.range(at: 1), in: trimmed),
               let labelRange = Range(match.range(at: 2), in: trimmed),
               let ts = parseClockTimestamp(String(trimmed[clockRange])) {
                let label = String(trimmed[labelRange]).trimmingCharacters(in: .whitespaces)
                if !label.isEmpty && out.count < maxMarkersCount {
                    out.append(MeetingMarker(timestamp: ts, label: label))
                }
            }
        }
        return out.isEmpty ? nil : out
    }

    private static func extractTimestampedSegments(from text: String) throws -> [MeetingSegment]? {
        // Matches: optional "**", "[", HH:MM:SS or MM:SS, optional metadata (" · Speaker", " · FR", " · Speaker · FR"), "]", optional "**", optional ":", whitespace, text.
        let pattern = #"^\s*(?:\*\*)?\[(\d{1,2}:\d{2}(?::\d{2})?)([^\]]*)\](?:\*\*)?\s*:?\s*(.+)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let knownLangCodes = Set(DictationLanguage.concreteLanguages.map(\.rawValue))

        let lines = text.components(separatedBy: "\n")
        var preambleLines: [String] = []
        var segments: [MeetingSegment] = []
        var timestampedMatchCount = 0

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
            if let match = regex.firstMatch(in: line, range: nsRange),
               let clockRange = Range(match.range(at: 1), in: line),
               let metaRange = Range(match.range(at: 2), in: line),
               let bodyRange = Range(match.range(at: 3), in: line),
               let ts = parseClockTimestamp(String(line[clockRange])) {
                let rawMeta = String(line[metaRange]).trimmingCharacters(in: .whitespaces)
                var langCode: String? = nil
                var speakerName: String? = nil
                if !rawMeta.isEmpty {
                    let metaParts = rawMeta
                        .components(separatedBy: CharacterSet(charactersIn: "·•|"))
                        .map { $0.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "-"))) }
                        .filter { !$0.isEmpty }
                    if var remaining = metaParts.isEmpty ? nil : metaParts {
                        if let last = remaining.last, knownLangCodes.contains(last.lowercased()) {
                            langCode = last.lowercased()
                            remaining.removeLast()
                        }
                        if !remaining.isEmpty {
                            let joinedSpeaker = remaining.joined(separator: " · ")
                            speakerName = String(joinedSpeaker.prefix(80))
                        }
                    }
                }
                let segText = String(line[bodyRange]).trimmingCharacters(in: .whitespaces)
                if !segText.isEmpty {
                    if !preambleLines.isEmpty && segments.isEmpty {
                        segments.append(MeetingSegment(timestamp: 0, text: preambleLines.joined(separator: "\n"), languageCode: nil))
                        preambleLines.removeAll()
                    }
                    timestampedMatchCount += 1
                    if segments.count >= maxSegmentsCount {
                        throw VokelTransferError.manifestTooLarge
                    }
                    segments.append(MeetingSegment(
                        timestamp: ts,
                        text: segText,
                        languageCode: langCode,
                        speakerName: speakerName
                    ))
                }
            } else if segments.isEmpty {
                preambleLines.append(line)
            } else {
                segments[segments.count - 1].text += "\n" + line
            }
        }

        if timestampedMatchCount >= 2 || (timestampedMatchCount == 1 && segments.count == 1) {
            return segments
        }
        return nil
    }

    private static func parseClockTimestamp(_ clock: String) -> TimeInterval? {
        let parts = clock.split(separator: ":").compactMap { Int($0) }
        switch parts.count {
        case 2:
            guard parts[0] >= 0, parts[1] >= 0, parts[1] < 60 else { return nil }
            let val = TimeInterval(parts[0] * 60 + parts[1])
            return val <= maxTimestampSeconds ? val : nil
        case 3:
            guard parts[0] >= 0, parts[1] >= 0, parts[1] < 60, parts[2] >= 0, parts[2] < 60 else { return nil }
            let val = TimeInterval(parts[0] * 3600 + parts[1] * 60 + parts[2])
            return val <= maxTimestampSeconds ? val : nil
        default:
            return nil
        }
    }

    // MARK: - Helpers

    static func isStorageOrDiskError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError {
            return true
        }
        if error.domain == NSPOSIXErrorDomain && (error.code == Int(ENOSPC) || error.code == Int(EDQUOT)) {
            return true
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isStorageOrDiskError(underlying)
        }
        return false
    }

    private static func computeSizeAndSHA256(from reader: FileHandle, maxBytes: UInt64) throws -> (UInt64, String) {
        var hasher = SHA256()
        var total: UInt64 = 0
        while true {
            let done: Bool = try autoreleasepool {
                let chunk = try reader.read(upToCount: streamChunkSize) ?? Data()
                if chunk.isEmpty { return true }
                total += UInt64(chunk.count)
                if total > maxBytes {
                    throw VokelTransferError.audioTooLarge
                }
                hasher.update(data: chunk)
                return false
            }
            if done { break }
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (total, hex)
    }
}

/// Lazy `Transferable` wrapper so `.vokel` packages are only assembled when the user actually taps Share / AirDrop.
struct VokelPackageExportItem: Transferable {
    let record: DictationRecord

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .vokelPackage) { item in
            let url = try VokelTransferService.exportPackage(for: item.record)
            return SentTransferredFile(url)
        }
    }
}
