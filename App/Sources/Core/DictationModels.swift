import Foundation
import Observation

enum DictationLanguage: String, CaseIterable, Identifiable, Codable {
    case auto = "auto"
    case fr = "fr"
    case en = "en"
    case es = "es"
    case de = "de"
    case it = "it"
    case pt = "pt"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .auto: return L10n.tr("lang.auto.short")
        case .fr: return "FR"
        case .en: return "EN"
        case .es: return "ES"
        case .de: return "DE"
        case .it: return "IT"
        case .pt: return "PT"
        }
    }

    var displayName: String {
        switch self {
        case .auto: return L10n.tr("lang.auto")
        case .fr: return "Français"
        case .en: return "English"
        case .es: return "Español"
        case .de: return "Deutsch"
        case .it: return "Italiano"
        case .pt: return "Português"
        }
    }

    var modelPackName: String? {
        switch self {
        case .auto: return nil
        case .fr, .de: return "fr-de"
        case .en, .es, .it, .pt: return "en-es-it-pt"
        }
    }

    static var meetingLanguages: [DictationLanguage] {
        [.auto, .fr, .en, .es, .de, .it, .pt]
    }

    static var concreteLanguages: [DictationLanguage] {
        [.fr, .en, .es, .de, .it, .pt]
    }

    static func modelPack(forResolvedCode code: String) -> String {
        switch code.lowercased() {
        case "fr", "de": return "fr-de"
        default: return "en-es-it-pt"
        }
    }

    static func displayName(forCode code: String) -> String {
        DictationLanguage(rawValue: code.lowercased())?.displayName ?? code.uppercased()
    }
}

enum TranslationTarget: String, CaseIterable, Identifiable, Codable {
    case off = "off"
    case fr = "fr"
    case en = "en"
    case es = "es"
    case de = "de"
    case it = "it"
    case pt = "pt"

    var id: String { rawValue }
    var isEnabled: Bool { self != .off }
    var languageCode: String? { self == .off ? nil : rawValue }

    var shortLabel: String {
        switch self {
        case .off: return L10n.tr("translation.translate")
        case .fr: return "FR"
        case .en: return "EN"
        case .es: return "ES"
        case .de: return "DE"
        case .it: return "IT"
        case .pt: return "PT"
        }
    }

    var displayName: String {
        switch self {
        case .off: return L10n.tr("translation.off")
        case .fr: return "Français"
        case .en: return "English"
        case .es: return "Español"
        case .de: return "Deutsch"
        case .it: return "Italiano"
        case .pt: return "Português"
        }
    }

    var asDictationLanguage: DictationLanguage? {
        guard self != .off else { return nil }
        return DictationLanguage(rawValue: rawValue)
    }

    static func from(dictationLanguage: DictationLanguage) -> TranslationTarget? {
        guard dictationLanguage != .auto else { return nil }
        return TranslationTarget(rawValue: dictationLanguage.rawValue)
    }
}

enum SpeechEngineChoice: String, CaseIterable, Identifiable, Codable {
    case tinyASR = "TinyASR"
    case appleSpeech = "Apple Speech"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .tinyASR: return L10n.tr("engine.tinyasr.subtitle")
        case .appleSpeech: return L10n.tr("engine.apple.subtitle")
        }
    }
}

enum AutoCopyTarget: String, CaseIterable, Identifiable, Codable {
    case translationWhenActive = "translation"
    case original = "original"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .translationWhenActive: return L10n.tr("autocopy.translation")
        case .original: return L10n.tr("autocopy.original")
        }
    }
}

enum AppThemeMode: String, CaseIterable, Identifiable, Codable {
    case dark
    case system
    case light

    var id: String { rawValue }

    var label: String {
        switch self {
        case .dark: return L10n.tr("settings.appearance.dark")
        case .system: return L10n.tr("settings.appearance.system")
        case .light: return L10n.tr("settings.appearance.light")
        }
    }
}

enum SpeechRatePreset: String, CaseIterable, Identifiable, Codable {
    case slow
    case normal
    case fast

    var id: String { rawValue }

    var rateValue: Float {
        switch self {
        case .slow: return 0.42
        case .normal: return 0.50
        case .fast: return 0.57
        }
    }

    var label: String {
        switch self {
        case .slow: return L10n.tr("settings.speech_rate.slow")
        case .normal: return L10n.tr("settings.speech_rate.normal")
        case .fast: return L10n.tr("settings.speech_rate.fast")
        }
    }
}

enum RecordingKind: String, Codable, Equatable, Sendable {
    case dictation
    case meeting
}

struct MeetingMarker: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let timestamp: TimeInterval
    var label: String

    init(id: UUID = UUID(), timestamp: TimeInterval, label: String) {
        self.id = id
        self.timestamp = timestamp
        self.label = label
    }
}

struct MeetingSegment: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let timestamp: TimeInterval
    var text: String
    var languageCode: String?

    init(id: UUID = UUID(), timestamp: TimeInterval, text: String, languageCode: String? = nil) {
        self.id = id
        self.timestamp = timestamp
        self.text = text
        self.languageCode = languageCode
    }
}

struct MeetingAction: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var task: String
    var owner: String?
    var dueDate: String?
    var isCompleted: Bool

    init(
        id: UUID = UUID(),
        task: String,
        owner: String? = nil,
        dueDate: String? = nil,
        isCompleted: Bool = false
    ) {
        self.id = id
        self.task = task
        self.owner = owner
        self.dueDate = dueDate
        self.isCompleted = isCompleted
    }
}

struct MeetingReport: Codable, Equatable, Sendable {
    var executiveSummary: String
    var keyPoints: [String]
    var decisions: [String]
    var actions: [MeetingAction]
    let generatedAt: Date

    init(
        executiveSummary: String,
        keyPoints: [String],
        decisions: [String],
        actions: [MeetingAction],
        generatedAt: Date = Date()
    ) {
        self.executiveSummary = executiveSummary
        self.keyPoints = keyPoints
        self.decisions = decisions
        self.actions = actions
        self.generatedAt = generatedAt
    }
}

struct MeetingReportCoverage: Codable, Equatable, Sendable {
    let processedBlocks: Int
    let totalBlocks: Int
    let skippedBlocks: Int

    var isPartial: Bool { skippedBlocks > 0 && processedBlocks > 0 }
}

enum MeetingReportStatus: String, Codable, Equatable, Sendable {
    case none
    case generating
    case ready
    case partial
    case failed
}

struct DictationRecord: Codable, Identifiable, Equatable {
    let id: UUID
    let createdAt: Date
    var kind: RecordingKind
    var title: String?
    var text: String
    let languageCode: String
    let engineUsed: String
    var audioDurationSeconds: Double
    let processingSeconds: Double
    var translatedText: String?
    var targetLanguageCode: String?
    var audioFilename: String?
    var markers: [MeetingMarker]?
    var segments: [MeetingSegment]?
    var meetingReport: MeetingReport?
    var reportStatus: MeetingReportStatus?
    var reportError: String?
    var reportCoverage: MeetingReportCoverage?

    init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        kind: RecordingKind = .dictation,
        title: String? = nil,
        text: String,
        languageCode: String,
        engineUsed: String,
        audioDurationSeconds: Double,
        processingSeconds: Double,
        translatedText: String? = nil,
        targetLanguageCode: String? = nil,
        audioFilename: String? = nil,
        markers: [MeetingMarker]? = nil,
        segments: [MeetingSegment]? = nil,
        meetingReport: MeetingReport? = nil,
        reportStatus: MeetingReportStatus? = nil,
        reportError: String? = nil,
        reportCoverage: MeetingReportCoverage? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.kind = kind
        self.title = title
        self.text = text
        self.languageCode = languageCode
        self.engineUsed = engineUsed
        self.audioDurationSeconds = audioDurationSeconds
        self.processingSeconds = processingSeconds
        self.translatedText = translatedText
        self.targetLanguageCode = targetLanguageCode
        self.audioFilename = audioFilename
        self.markers = markers
        self.segments = segments
        self.meetingReport = meetingReport
        self.reportStatus = reportStatus
        self.reportError = reportError
        self.reportCoverage = reportCoverage
    }

    private enum CodingKeys: String, CodingKey {
        case id, createdAt, kind, title, text, languageCode, engineUsed
        case audioDurationSeconds, processingSeconds
        case translatedText, targetLanguageCode, audioFilename
        case markers, segments, meetingReport, reportStatus, reportError, reportCoverage
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.createdAt = try c.decode(Date.self, forKey: .createdAt)
        self.kind = try c.decodeIfPresent(RecordingKind.self, forKey: .kind) ?? .dictation
        self.title = try c.decodeIfPresent(String.self, forKey: .title)
        self.text = try c.decode(String.self, forKey: .text)
        self.languageCode = try c.decode(String.self, forKey: .languageCode)
        self.engineUsed = try c.decode(String.self, forKey: .engineUsed)
        self.audioDurationSeconds = try c.decode(Double.self, forKey: .audioDurationSeconds)
        self.processingSeconds = try c.decode(Double.self, forKey: .processingSeconds)
        self.translatedText = try c.decodeIfPresent(String.self, forKey: .translatedText)
        self.targetLanguageCode = try c.decodeIfPresent(String.self, forKey: .targetLanguageCode)
        self.audioFilename = try c.decodeIfPresent(String.self, forKey: .audioFilename)
        self.markers = try c.decodeIfPresent([MeetingMarker].self, forKey: .markers)
        self.segments = try c.decodeIfPresent([MeetingSegment].self, forKey: .segments)
        self.meetingReport = try c.decodeIfPresent(MeetingReport.self, forKey: .meetingReport)
        self.reportStatus = try c.decodeIfPresent(MeetingReportStatus.self, forKey: .reportStatus)
        self.reportError = try c.decodeIfPresent(String.self, forKey: .reportError)
        self.reportCoverage = try c.decodeIfPresent(MeetingReportCoverage.self, forKey: .reportCoverage)
    }

    var displayTitle: String {
        if let t = title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            return t
        }
        if kind == .meeting {
            let formatted = createdAt.formatted(date: .abbreviated, time: .shortened)
            return L10n.tr("meeting.default_title", formatted)
        }
        let firstLine = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var formattedDuration: String {
        DurationFormatter.compact(audioDurationSeconds)
    }
}

enum DurationFormatter {
    static let maxDisplayableSeconds: Double = 7 * 86_400

    private static func clampedTotalSeconds(_ seconds: Double, rounded: Bool) -> Int {
        guard seconds.isFinite else { return 0 }
        let clamped = min(max(0, seconds), maxDisplayableSeconds)
        return Int(rounded ? clamped.rounded() : clamped)
    }

    static func compact(_ seconds: Double) -> String {
        let total = clampedTotalSeconds(seconds, rounded: true)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return m > 0
                ? L10n.tr("duration.hours_minutes", h, m)
                : L10n.tr("duration.hours", h)
        }
        if m > 0 {
            return L10n.tr("duration.minutes", m)
        }
        return L10n.tr("duration.seconds", s)
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let total = clampedTotalSeconds(seconds, rounded: false)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%02d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

@Observable
final class HistoryStore {
    private(set) var records: [DictationRecord] = []
    private(set) var lastQuarantinedBackupURL: URL?
    private(set) var lastPersistenceError: String?
    private var persistBlockedDueToReadFailure = false
    private let fileURL: URL
    private let recordingsDirectory: URL
    private let maxDictationCount = 200

    init(fileURL: URL? = nil, recordingsDirectory: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
            self.recordingsDirectory = recordingsDirectory
                ?? fileURL.deletingLastPathComponent().appendingPathComponent("Recordings", isDirectory: true)
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let dir = support.appendingPathComponent("Vokel", isDirectory: true)
            let legacyDir = support.appendingPathComponent("TinyDictate", isDirectory: true)
            if !FileManager.default.fileExists(atPath: dir.path),
               FileManager.default.fileExists(atPath: legacyDir.path) {
                try? FileManager.default.moveItem(at: legacyDir, to: dir)
            }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.fileURL = dir.appendingPathComponent("history.json")
            self.recordingsDirectory = recordingsDirectory ?? AudioStorage.recordingsDirectory
        }
        load()
    }

    private func load() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else {
            records = []
            persistBlockedDueToReadFailure = false
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            if data.isEmpty {
                records = []
                persistBlockedDueToReadFailure = false
                return
            }
            records = try JSONDecoder().decode([DictationRecord].self, from: data)
            persistBlockedDueToReadFailure = false
        } catch {
            // Never silently overwrite an unreadable or corrupt history.json with an empty array.
            let stamp = Int(Date().timeIntervalSince1970)
            let quarantineURL = fileURL.deletingLastPathComponent()
                .appendingPathComponent("history.corrupt.\(stamp).json")
            do {
                if fm.fileExists(atPath: quarantineURL.path) {
                    try fm.removeItem(at: quarantineURL)
                }
                try fm.moveItem(at: fileURL, to: quarantineURL)
                lastQuarantinedBackupURL = quarantineURL
                persistBlockedDueToReadFailure = false
            } catch {
                // If we couldn't safely quarantine the original file, refuse destructive overwrites.
                persistBlockedDueToReadFailure = true
            }
            lastPersistenceError = error.localizedDescription
            records = []
        }
    }

    @discardableResult
    private func persist() -> Bool {
        guard !persistBlockedDueToReadFailure else { return false }
        do {
            let data = try JSONEncoder().encode(records)
            try data.write(to: fileURL, options: .atomic)
            lastPersistenceError = nil
            return true
        } catch {
            lastPersistenceError = error.localizedDescription
            return false
        }
    }

    /// Reconciles any meeting left stuck in `.generating` after an unexpected app termination.
    func reconcileOrphanedGeneratingReports() {
        var changed = false
        for idx in records.indices {
            if records[idx].reportStatus == .generating {
                if records[idx].meetingReport != nil {
                    records[idx].reportStatus = (records[idx].reportCoverage?.isPartial == true) ? .partial : .ready
                    records[idx].reportError = nil
                } else {
                    records[idx].reportStatus = .failed
                    records[idx].reportError = L10n.tr("error.meeting.interrupted_generation")
                }
                changed = true
            }
        }
        if changed {
            persist()
        }
    }

    func record(for id: UUID) -> DictationRecord? {
        records.first { $0.id == id }
    }

    @discardableResult
    func append(_ record: DictationRecord) -> Bool {
        let previousRecords = records
        var candidate = records
        candidate.insert(record, at: 0)
        // Enforce rolling limit ONLY on quick dictations; meetings are never silently evicted.
        var dictationSeen = 0
        var kept: [DictationRecord] = []
        var evictedAudioFilenames: [String] = []
        for item in candidate {
            if item.kind == .meeting {
                kept.append(item)
            } else {
                dictationSeen += 1
                if dictationSeen <= maxDictationCount {
                    kept.append(item)
                } else if let audio = item.audioFilename, !audio.isEmpty {
                    evictedAudioFilenames.append(audio)
                }
            }
        }
        records = kept
        guard persist() else {
            // Roll back atomically so evicted records and their audio files are never lost on disk-full/write error.
            records = previousRecords
            return false
        }
        for filename in evictedAudioFilenames {
            AudioStorage.deleteFile(named: filename, directory: recordingsDirectory)
        }
        return true
    }

    func update(
        id: UUID,
        text: String,
        translatedText: String? = nil,
        targetLanguageCode: String? = nil,
        clearTranslation: Bool = false,
        audioFilename: String? = nil,
        audioDurationSeconds: Double? = nil,
        segments: [MeetingSegment]? = nil
    ) {
        guard let idx = records.firstIndex(where: { $0.id == id }) else { return }
        let textChanged = records[idx].text != text
        records[idx].text = text
        if clearTranslation {
            records[idx].translatedText = nil
            records[idx].targetLanguageCode = nil
        } else {
            if let translatedText {
                records[idx].translatedText = translatedText
            }
            if let targetLanguageCode {
                records[idx].targetLanguageCode = targetLanguageCode
            }
        }
        if let audioFilename {
            records[idx].audioFilename = audioFilename
        }
        if let audioDurationSeconds {
            records[idx].audioDurationSeconds = audioDurationSeconds
        }
        if let segments {
            records[idx].segments = segments
        } else if textChanged && records[idx].kind == .dictation {
            // Invalidate stale timed segments whenever a dictation's canonical text is edited or resumed.
            records[idx].segments = nil
        }
        persist()
    }

    func updateAudioFilename(id: UUID, filename: String?) {
        guard let idx = records.firstIndex(where: { $0.id == id }) else { return }
        records[idx].audioFilename = filename
        persist()
    }

    func rename(id: UUID, title: String?) {
        guard let idx = records.firstIndex(where: { $0.id == id }) else { return }
        let cleaned = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        records[idx].title = (cleaned?.isEmpty == true) ? nil : cleaned
        persist()
    }

    func updateMeetingReport(
        id: UUID,
        report: MeetingReport?,
        status: MeetingReportStatus,
        error: String? = nil,
        coverage: MeetingReportCoverage? = nil
    ) {
        guard let idx = records.firstIndex(where: { $0.id == id }) else { return }
        if var newReport = report {
            // Preserve previously completed action checkboxes across report regenerations.
            if let oldActions = records[idx].meetingReport?.actions, !oldActions.isEmpty {
                let completedKeys = Set(
                    oldActions.filter(\.isCompleted).map {
                        "\($0.task.lowercased())|\(($0.owner ?? "").lowercased())"
                    }
                )
                for aIdx in newReport.actions.indices {
                    let key = "\(newReport.actions[aIdx].task.lowercased())|\((newReport.actions[aIdx].owner ?? "").lowercased())"
                    if completedKeys.contains(key) {
                        newReport.actions[aIdx].isCompleted = true
                    }
                }
            }
            records[idx].meetingReport = newReport
        }
        records[idx].reportStatus = status
        records[idx].reportError = error
        if let coverage {
            records[idx].reportCoverage = coverage
        } else if status == .generating {
            records[idx].reportCoverage = nil
        }
        persist()
    }

    func toggleMeetingAction(recordID: UUID, actionID: UUID) {
        guard let idx = records.firstIndex(where: { $0.id == recordID }),
              var report = records[idx].meetingReport,
              let aIdx = report.actions.firstIndex(where: { $0.id == actionID }) else { return }
        report.actions[aIdx].isCompleted.toggle()
        records[idx].meetingReport = report
        persist()
    }

    func renameMarker(recordID: UUID, markerID: UUID, label: String) {
        guard let idx = records.firstIndex(where: { $0.id == recordID }),
              var markers = records[idx].markers,
              let mIdx = markers.firstIndex(where: { $0.id == markerID }) else { return }
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        markers[mIdx].label = trimmed
        records[idx].markers = markers
        persist()
    }

    func delete(id: UUID) {
        if let existing = records.first(where: { $0.id == id }) {
            AudioStorage.deleteFile(named: existing.audioFilename, directory: recordingsDirectory)
        }
        records.removeAll { $0.id == id }
        persist()
    }

    func clearAudioOnly() {
        for idx in records.indices {
            AudioStorage.deleteFile(named: records[idx].audioFilename, directory: recordingsDirectory)
            records[idx].audioFilename = nil
        }
        AudioStorage.deleteAllFiles(in: recordingsDirectory)
        persist()
    }

    func clearAll() {
        for rec in records {
            AudioStorage.deleteFile(named: rec.audioFilename, directory: recordingsDirectory)
        }
        AudioStorage.deleteAllFiles(in: recordingsDirectory)
        records.removeAll()
        persist()
    }
}
