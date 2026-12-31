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

enum MeetingSegmentKind: String, Codable, Equatable, Sendable {
    case speech
    case interruption
    case system
}

enum MeetingReportTemplate: String, CaseIterable, Identifiable, Codable, Equatable, Sendable {
    case auto
    case standard
    case roundtable

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return L10n.tr("meeting.template.auto")
        case .standard: return L10n.tr("meeting.template.standard")
        case .roundtable: return L10n.tr("meeting.template.roundtable")
        }
    }
}

struct MeetingSpeakerProfile: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var displayName: String?
    var speakingSeconds: Double
    var sampleStartSeconds: Double
    var sampleEndSeconds: Double
    var turnCount: Int

    var resolvedLabel: String {
        if let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        let number = id.trimmingCharacters(in: CharacterSet.decimalDigits.inverted)
        if let n = Int(number), n > 0 {
            return L10n.tr("diarization.speaker_default", n)
        }
        return id
    }
}

struct MeetingSegment: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let timestamp: TimeInterval
    var endTimestamp: TimeInterval?
    var text: String
    var languageCode: String?
    var kind: MeetingSegmentKind?
    var speakerID: String?
    var speakerName: String?

    init(
        id: UUID = UUID(),
        timestamp: TimeInterval,
        endTimestamp: TimeInterval? = nil,
        text: String,
        languageCode: String? = nil,
        kind: MeetingSegmentKind? = nil,
        speakerID: String? = nil,
        speakerName: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.endTimestamp = endTimestamp
        self.text = text
        self.languageCode = languageCode
        self.kind = kind
        self.speakerID = speakerID
        self.speakerName = speakerName
    }

    var effectiveKind: MeetingSegmentKind {
        if let kind { return kind }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
            let lower = trimmed.lowercased()
            if lower.contains("interrupt") || lower.contains("interromp")
                || lower.contains("unterbrochen") || lower.contains("interrumpid")
                || lower.contains("interrott") {
                return .interruption
            }
        }
        return .speech
    }

    var isSpeech: Bool { effectiveKind == .speech }

    var displaySpeakerLabel: String? {
        if let name = speakerName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        if let speakerID, !speakerID.isEmpty {
            let number = speakerID.trimmingCharacters(in: CharacterSet.decimalDigits.inverted)
            if let n = Int(number), n > 0 {
                return L10n.tr("diarization.speaker_default", n)
            }
            return speakerID
        }
        return nil
    }
}

struct MeetingAction: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var task: String
    var owner: String?
    var dueDate: String?
    var isCompleted: Bool
    var evidenceQuote: String?
    var timestamp: TimeInterval?

    init(
        id: UUID = UUID(),
        task: String,
        owner: String? = nil,
        dueDate: String? = nil,
        isCompleted: Bool = false,
        evidenceQuote: String? = nil,
        timestamp: TimeInterval? = nil
    ) {
        self.id = id
        self.task = task
        self.owner = owner
        self.dueDate = dueDate
        self.isCompleted = isCompleted
        self.evidenceQuote = evidenceQuote
        self.timestamp = timestamp
    }
}

struct ParticipantSummary: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    var isConfirmed: Bool
    var summary: String
    var achievements: [String]
    var objectives: [String]
    var commitments: [String]

    init(
        id: UUID = UUID(),
        name: String,
        isConfirmed: Bool = true,
        summary: String,
        achievements: [String] = [],
        objectives: [String] = [],
        commitments: [String] = []
    ) {
        self.id = id
        self.name = name
        self.isConfirmed = isConfirmed
        self.summary = summary
        self.achievements = achievements
        self.objectives = objectives
        self.commitments = commitments
    }
}

struct MeetingReportDiagnostics: Codable, Equatable, Sendable {
    let extractedBlocks: Int
    let skippedBlocks: Int
    let extractedFacts: Int
    let retainedFacts: Int
    let detectedSpeakers: Int
    let usedDiarization: Bool
    let deterministicFallbacks: Int
}

struct MeetingReport: Codable, Equatable, Sendable {
    var executiveSummary: String
    var keyPoints: [String]
    var decisions: [String]
    var actions: [MeetingAction]
    let generatedAt: Date
    var participantsSummary: [ParticipantSummary]?
    var recommendations: [String]?
    var templateUsed: MeetingReportTemplate?
    var diagnostics: MeetingReportDiagnostics?

    init(
        executiveSummary: String,
        keyPoints: [String],
        decisions: [String],
        actions: [MeetingAction],
        generatedAt: Date = Date(),
        participantsSummary: [ParticipantSummary]? = nil,
        recommendations: [String]? = nil,
        templateUsed: MeetingReportTemplate? = nil,
        diagnostics: MeetingReportDiagnostics? = nil
    ) {
        self.executiveSummary = executiveSummary
        self.keyPoints = keyPoints
        self.decisions = decisions
        self.actions = actions
        self.generatedAt = generatedAt
        self.participantsSummary = participantsSummary
        self.recommendations = recommendations
        self.templateUsed = templateUsed
        self.diagnostics = diagnostics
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
    var languageCode: String
    var engineUsed: String
    var audioDurationSeconds: Double
    var processingSeconds: Double
    var translatedText: String?
    var targetLanguageCode: String?
    var audioFilename: String?
    var markers: [MeetingMarker]?
    var segments: [MeetingSegment]?
    var meetingReport: MeetingReport?
    var reportStatus: MeetingReportStatus?
    var reportError: String?
    var reportCoverage: MeetingReportCoverage?
    var participants: [String]?
    var meetingVocabulary: [String]?
    var speakerProfiles: [MeetingSpeakerProfile]?
    var reportTemplate: MeetingReportTemplate?
    var previousTranscriptText: String?
    var previousSegments: [MeetingSegment]?
    var previousLanguageCode: String?
    var previousSpeakerProfiles: [MeetingSpeakerProfile]?
    var sourceRevision: Int?

    var effectiveSourceRevision: Int { sourceRevision ?? 0 }

    /// Protected from rolling 200-dictation eviction (meetings or dictations enriched with report/speakers/participants).
    var isProtectedFromRollingEviction: Bool {
        kind == .meeting
            || meetingReport != nil
            || !(participants?.isEmpty ?? true)
            || !(speakerProfiles?.isEmpty ?? true)
    }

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
        reportCoverage: MeetingReportCoverage? = nil,
        participants: [String]? = nil,
        meetingVocabulary: [String]? = nil,
        speakerProfiles: [MeetingSpeakerProfile]? = nil,
        reportTemplate: MeetingReportTemplate? = nil,
        previousTranscriptText: String? = nil,
        previousSegments: [MeetingSegment]? = nil,
        previousLanguageCode: String? = nil,
        previousSpeakerProfiles: [MeetingSpeakerProfile]? = nil,
        sourceRevision: Int? = nil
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
        self.participants = participants
        self.meetingVocabulary = meetingVocabulary
        self.speakerProfiles = speakerProfiles
        self.reportTemplate = reportTemplate
        self.previousTranscriptText = previousTranscriptText
        self.previousSegments = previousSegments
        self.previousLanguageCode = previousLanguageCode
        self.previousSpeakerProfiles = previousSpeakerProfiles
        self.sourceRevision = sourceRevision
    }

    private enum CodingKeys: String, CodingKey {
        case id, createdAt, kind, title, text, languageCode, engineUsed
        case audioDurationSeconds, processingSeconds
        case translatedText, targetLanguageCode, audioFilename
        case markers, segments, meetingReport, reportStatus, reportError, reportCoverage
        case participants, meetingVocabulary, speakerProfiles, reportTemplate
        case previousTranscriptText, previousSegments, previousLanguageCode, previousSpeakerProfiles, sourceRevision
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
        self.participants = try c.decodeIfPresent([String].self, forKey: .participants)
        self.meetingVocabulary = try c.decodeIfPresent([String].self, forKey: .meetingVocabulary)
        self.speakerProfiles = try c.decodeIfPresent([MeetingSpeakerProfile].self, forKey: .speakerProfiles)
        self.reportTemplate = try c.decodeIfPresent(MeetingReportTemplate.self, forKey: .reportTemplate)
        self.previousTranscriptText = try c.decodeIfPresent(String.self, forKey: .previousTranscriptText)
        self.previousSegments = try c.decodeIfPresent([MeetingSegment].self, forKey: .previousSegments)
        self.previousLanguageCode = try c.decodeIfPresent(String.self, forKey: .previousLanguageCode)
        self.previousSpeakerProfiles = try c.decodeIfPresent([MeetingSpeakerProfile].self, forKey: .previousSpeakerProfiles)
        self.sourceRevision = try c.decodeIfPresent(Int.self, forKey: .sourceRevision)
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
    private(set) var persistBlockedDueToReadFailure = false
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
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            lastPersistenceError = nil
            return true
        } catch {
            lastPersistenceError = error.localizedDescription
            return false
        }
    }

    /// Reconciles any meeting left stuck in `.generating` after an unexpected app termination.
    func reconcileOrphanedGeneratingReports(
        hasResumableCheckpoint: ((DictationRecord) -> Bool)? = nil
    ) {
        var changed = false
        for idx in records.indices {
            if records[idx].reportStatus == .generating {
                if records[idx].meetingReport != nil {
                    records[idx].reportStatus = (records[idx].reportCoverage?.isPartial == true) ? .partial : .ready
                    records[idx].reportError = nil
                } else if hasResumableCheckpoint?(records[idx]) == true {
                    records[idx].reportStatus = MeetingReportStatus.none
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
            if item.isProtectedFromRollingEviction {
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

    @discardableResult
    func updateAudioFilename(id: UUID, filename: String?) -> Bool {
        guard let idx = records.firstIndex(where: { $0.id == id }) else { return false }
        let snapshot = records
        records[idx].audioFilename = filename
        guard persist() else {
            records = snapshot
            return false
        }
        return true
    }

    func rename(id: UUID, title: String?) {
        guard let idx = records.firstIndex(where: { $0.id == id }) else { return }
        let cleaned = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        records[idx].title = (cleaned?.isEmpty == true) ? nil : cleaned
        persist()
    }

    @discardableResult
    func updateMeetingContext(
        id: UUID,
        participants: [String],
        vocabulary: [String],
        template: MeetingReportTemplate
    ) -> Bool {
        guard let idx = records.firstIndex(where: { $0.id == id }) else { return false }
        let cleanedParticipants = Self.deduplicatedTerms(participants, maxCount: 50)
        let cleanedVocab = Self.deduplicatedTerms(vocabulary, maxCount: 100)
        let nextParticipants = cleanedParticipants.isEmpty ? nil : cleanedParticipants
        let nextVocab = cleanedVocab.isEmpty ? nil : cleanedVocab
        let currentTemplate = records[idx].reportTemplate ?? .auto
        // No-op close must NOT bump sourceRevision (avoids aborting an in-flight report unnecessarily).
        if records[idx].participants == nextParticipants
            && records[idx].meetingVocabulary == nextVocab
            && currentTemplate == template {
            return true
        }
        let snapshot = records
        records[idx].participants = nextParticipants
        records[idx].meetingVocabulary = nextVocab
        records[idx].reportTemplate = template
        records[idx].sourceRevision = records[idx].effectiveSourceRevision + 1
        guard persist() else {
            records = snapshot
            return false
        }
        return true
    }

    @discardableResult
    func updateDiarization(
        id: UUID,
        speakerProfiles: [MeetingSpeakerProfile],
        segments: [MeetingSegment]?
    ) -> Bool {
        guard let idx = records.firstIndex(where: { $0.id == id }) else { return false }
        let snapshot = records
        // Deduplicate speaker profiles defensively by ID before persistence.
        var seenIDs = Set<String>()
        let uniqueProfiles = speakerProfiles.filter { seenIDs.insert($0.id).inserted }
        records[idx].speakerProfiles = uniqueProfiles.isEmpty ? nil : uniqueProfiles
        if let segments {
            records[idx].segments = segments
        }
        records[idx].sourceRevision = records[idx].effectiveSourceRevision + 1
        guard persist() else {
            records = snapshot
            return false
        }
        return true
    }

    @discardableResult
    func assignSpeakerName(recordID: UUID, speakerID: String, name: String?) -> Bool {
        guard let idx = records.firstIndex(where: { $0.id == recordID }) else { return false }
        let snapshot = records
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmed.flatMap { $0.isEmpty ? nil : String($0.prefix(80)) }

        var previousNameOnThisSpeaker: String?
        if var profiles = records[idx].speakerProfiles,
           let pIdx = profiles.firstIndex(where: { $0.id == speakerID }) {
            previousNameOnThisSpeaker = profiles[pIdx].displayName
            profiles[pIdx].displayName = resolvedName
            records[idx].speakerProfiles = profiles
        }
        if var segs = records[idx].segments {
            for sIdx in segs.indices where segs[sIdx].speakerID == speakerID {
                segs[sIdx].speakerName = resolvedName
            }
            records[idx].segments = segs
        }

        // Update participants list using the same caps and deduplication rules.
        var current = records[idx].participants ?? []
        if let oldName = previousNameOnThisSpeaker,
           resolvedName?.caseInsensitiveCompare(oldName) != .orderedSame {
            let stillUsedByOther = (records[idx].speakerProfiles ?? []).contains {
                $0.id != speakerID && $0.displayName?.caseInsensitiveCompare(oldName) == .orderedSame
            }
            if !stillUsedByOther {
                current.removeAll { $0.caseInsensitiveCompare(oldName) == .orderedSame }
            }
        }
        if let resolvedName {
            current.append(resolvedName)
        }
        let deduped = Self.deduplicatedTerms(current, maxCount: 50)
        records[idx].participants = deduped.isEmpty ? nil : deduped
        records[idx].sourceRevision = records[idx].effectiveSourceRevision + 1

        guard persist() else {
            records = snapshot
            return false
        }
        return true
    }

    /// Replaces the transcript with a refined re-ASR result transactionally.
    /// Refuses empty text, keeps a recoverable backup of the previous version, invalidates stale translation & report,
    /// and rolls back in-memory state if persistence fails.
    @discardableResult
    func updateRefinedTranscript(
        id: UUID,
        text: String,
        segments: [MeetingSegment],
        languageCode: String,
        processingSeconds: Double
    ) -> Bool {
        let cleanedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedText.isEmpty,
              let idx = records.firstIndex(where: { $0.id == id }) else {
            return false
        }
        let snapshot = records
        let priorText = records[idx].text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !priorText.isEmpty {
            records[idx].previousTranscriptText = records[idx].text
            records[idx].previousSegments = records[idx].segments
            records[idx].previousLanguageCode = records[idx].languageCode
            records[idx].previousSpeakerProfiles = records[idx].speakerProfiles
        }
        records[idx].text = cleanedText
        records[idx].segments = segments.isEmpty ? nil : segments
        records[idx].languageCode = languageCode
        records[idx].processingSeconds = processingSeconds
        records[idx].engineUsed = SpeechEngineChoice.tinyASR.rawValue
        // Invalidate derived translation & stale report tied to the previous transcript.
        records[idx].translatedText = nil
        records[idx].targetLanguageCode = nil
        records[idx].meetingReport = nil
        records[idx].reportStatus = MeetingReportStatus.none
        records[idx].reportCoverage = nil
        records[idx].reportError = nil
        records[idx].sourceRevision = records[idx].effectiveSourceRevision + 1

        guard persist() else {
            records = snapshot
            return false
        }
        return true
    }

    /// Restores the transcript, segments, language, and speaker profiles saved prior to refined re-transcription.
    @discardableResult
    func restorePreviousTranscript(id: UUID) -> Bool {
        guard let idx = records.firstIndex(where: { $0.id == id }),
              let backupText = records[idx].previousTranscriptText,
              !backupText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        let snapshot = records
        let currentText = records[idx].text
        let currentSegments = records[idx].segments
        let currentLang = records[idx].languageCode
        let currentProfiles = records[idx].speakerProfiles

        records[idx].text = backupText
        records[idx].segments = records[idx].previousSegments
        if let prevLang = records[idx].previousLanguageCode, !prevLang.isEmpty {
            records[idx].languageCode = prevLang
        }
        records[idx].speakerProfiles = records[idx].previousSpeakerProfiles

        records[idx].previousTranscriptText = currentText
        records[idx].previousSegments = currentSegments
        records[idx].previousLanguageCode = currentLang
        records[idx].previousSpeakerProfiles = currentProfiles

        records[idx].translatedText = nil
        records[idx].targetLanguageCode = nil
        records[idx].meetingReport = nil
        records[idx].reportStatus = MeetingReportStatus.none
        records[idx].reportCoverage = nil
        records[idx].reportError = nil
        records[idx].sourceRevision = records[idx].effectiveSourceRevision + 1
        guard persist() else {
            records = snapshot
            return false
        }
        return true
    }

    /// Resets `.generating` status safely if an in-flight report was invalidated by a concurrent source edit.
    func reconcileStaleGeneratingStatus(id: UUID) {
        guard let idx = records.firstIndex(where: { $0.id == id }),
              records[idx].reportStatus == .generating else { return }
        let snapshot = records
        if records[idx].meetingReport != nil {
            records[idx].reportStatus = records[idx].reportCoverage?.isPartial == true ? .partial : .ready
        } else {
            records[idx].reportStatus = MeetingReportStatus.none
        }
        if !persist() {
            records = snapshot
        }
    }

    private static func deduplicatedTerms(_ raw: [String], maxCount: Int) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for item in raw {
            let trimmed = String(item.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            if seen.insert(key).inserted {
                out.append(trimmed)
                if out.count >= maxCount { break }
            }
        }
        return out
    }

    @discardableResult
    func updateMeetingReport(
        id: UUID,
        report: MeetingReport?,
        status: MeetingReportStatus,
        error: String? = nil,
        coverage: MeetingReportCoverage? = nil,
        expectedSourceRevision: Int? = nil
    ) -> Bool {
        guard let idx = records.firstIndex(where: { $0.id == id }) else { return false }
        if let expectedSourceRevision, records[idx].effectiveSourceRevision != expectedSourceRevision {
            return false
        }
        let snapshot = records
        if var newReport = report {
            // Preserve previously completed action checkboxes across report regenerations:
            // 1) Exact match on (task, owner, dueDate, occurrence) so same task at two different deadlines never cross-pollinates.
            // 2) Fallback match on (task, owner) ONLY when that (task, owner) pair is unique in both old and new lists.
            if let oldActions = records[idx].meetingReport?.actions, !oldActions.isEmpty {
                var oldExactCounts: [String: Int] = [:]
                var completedExact = Set<String>()
                var oldPairTotals: [String: Int] = [:]
                var completedUniquePairs = Set<String>()
                for old in oldActions {
                    let pairKey = "\(old.task.lowercased())|\((old.owner ?? "").lowercased())"
                    oldPairTotals[pairKey, default: 0] += 1
                    let exactBase = "\(pairKey)|\((old.dueDate ?? "").lowercased())"
                    let occ = oldExactCounts[exactBase, default: 0]
                    oldExactCounts[exactBase] = occ + 1
                    if old.isCompleted {
                        completedExact.insert("\(exactBase)#\(occ)")
                        completedUniquePairs.insert(pairKey)
                    }
                }
                var newPairTotals: [String: Int] = [:]
                for act in newReport.actions {
                    let pairKey = "\(act.task.lowercased())|\((act.owner ?? "").lowercased())"
                    newPairTotals[pairKey, default: 0] += 1
                }
                var newExactCounts: [String: Int] = [:]
                for aIdx in newReport.actions.indices {
                    let act = newReport.actions[aIdx]
                    let pairKey = "\(act.task.lowercased())|\((act.owner ?? "").lowercased())"
                    let exactBase = "\(pairKey)|\((act.dueDate ?? "").lowercased())"
                    let occ = newExactCounts[exactBase, default: 0]
                    newExactCounts[exactBase] = occ + 1
                    if completedExact.contains("\(exactBase)#\(occ)") {
                        newReport.actions[aIdx].isCompleted = true
                    } else if oldPairTotals[pairKey] == 1 && newPairTotals[pairKey] == 1 && completedUniquePairs.contains(pairKey) {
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
        } else if status == .generating && records[idx].meetingReport == nil {
            records[idx].reportCoverage = nil
        }
        guard persist() else {
            records = snapshot
            return false
        }
        return true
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
