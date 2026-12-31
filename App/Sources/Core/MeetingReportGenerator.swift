import Foundation
import FoundationModels
import os
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum MeetingReportError: LocalizedError, Equatable {
    case emptyTranscript
    case modelUnavailable(String)
    case safetyFiltered
    case contextExceeded
    case rateLimited
    case timedOut
    case inferenceStalled
    case transientBackend(String)

    var errorDescription: String? {
        switch self {
        case .emptyTranscript:
            return L10n.tr("error.meeting.empty_transcript")
        case .modelUnavailable(let reason):
            return reason
        case .safetyFiltered:
            return L10n.tr("error.meeting.safety_filtered")
        case .contextExceeded:
            return L10n.tr("error.meeting.context_exceeded")
        case .rateLimited:
            return L10n.tr("error.meeting.rate_limited")
        case .timedOut:
            return L10n.tr("error.meeting.timed_out")
        case .inferenceStalled:
            return L10n.tr("error.meeting.inference_stalled")
        case .transientBackend(let detail):
            return detail.isEmpty ? L10n.tr("error.meeting.rate_limited") : detail
        }
    }
}

enum MeetingFactKind: String, Codable, Equatable, Sendable {
    case achievement
    case objective
    case commitment
    case decision
    case recommendation
    case topic

    init(rawNormalized raw: String) {
        let key = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en"))
        switch key {
        case "achievement", "realisation", "accomplishment", "bilan", "past":
            self = .achievement
        case "objective", "objectif", "goal", "plan":
            self = .objective
        case "commitment", "engagement", "action", "task", "todo":
            self = .commitment
        case "decision", "agreed":
            self = .decision
        case "recommendation", "recommandation", "advice", "conseil":
            self = .recommendation
        default:
            self = .topic
        }
    }
}

struct MeetingFact: Codable, Equatable, Sendable {
    let kind: MeetingFactKind
    let speaker: String?
    let speakerConfirmed: Bool
    let owner: String?
    let ownerConfirmed: Bool
    let text: String
    let dueDate: String?
    let evidenceQuote: String?
    let timestamp: TimeInterval?

    init(
        kind: MeetingFactKind,
        speaker: String? = nil,
        speakerConfirmed: Bool = true,
        owner: String? = nil,
        ownerConfirmed: Bool = true,
        text: String,
        dueDate: String? = nil,
        evidenceQuote: String? = nil,
        timestamp: TimeInterval? = nil
    ) {
        self.kind = kind
        self.speaker = speaker
        self.speakerConfirmed = speakerConfirmed
        self.owner = owner
        self.ownerConfirmed = ownerConfirmed
        self.text = text
        self.dueDate = dueDate
        self.evidenceQuote = evidenceQuote
        self.timestamp = timestamp
    }
}

struct ChunkExtractionResult: Codable, Sendable, Equatable {
    let summary: String
    let keyPoints: [String]
    let decisions: [String]
    let actions: [MeetingAction]
    let facts: [MeetingFact]
    let activeSpeakers: [String]

    init(
        summary: String,
        keyPoints: [String],
        decisions: [String],
        actions: [MeetingAction],
        facts: [MeetingFact] = [],
        activeSpeakers: [String] = []
    ) {
        self.summary = summary
        self.keyPoints = keyPoints
        self.decisions = decisions
        self.actions = actions
        self.facts = facts
        self.activeSpeakers = activeSpeakers
    }
}

struct ChunkSegmentSpan: Sendable, Equatable {
    let timestamp: Double
    let endTimestamp: Double?
    let text: String
}

struct TimedTranscriptChunk: Sendable, Equatable {
    let text: String
    let startTime: Double?
    let endTime: Double?
    let markersContext: String
    let speakerLabels: [String]
    let segmentSpans: [ChunkSegmentSpan]
    let hasUnlabeledSpeech: Bool

    init(
        text: String,
        startTime: Double?,
        endTime: Double?,
        markersContext: String,
        speakerLabels: [String] = [],
        segmentSpans: [ChunkSegmentSpan] = [],
        hasUnlabeledSpeech: Bool = false
    ) {
        self.text = text
        self.startTime = startTime
        self.endTime = endTime
        self.markersContext = markersContext
        self.speakerLabels = speakerLabels
        self.segmentSpans = segmentSpans
        self.hasUnlabeledSpeech = hasUnlabeledSpeech
    }
}

struct MeetingReportGenerationResult: Sendable, Equatable {
    let report: MeetingReport
    let coverage: MeetingReportCoverage
}

protocol MeetingSummarizerBackend: Sendable {
    func availability(for languageCode: String) -> ContextRefinerAvailability
    func extractChunk(
        text: String,
        markersContext: String,
        languageCode: String
    ) async throws -> ChunkExtractionResult
    func extractChunk(
        text: String,
        markersContext: String,
        title: String?,
        participants: [String],
        previousContext: String?,
        languageCode: String
    ) async throws -> ChunkExtractionResult
    func synthesizeParticipant(
        name: String,
        isConfirmed: Bool,
        facts: [MeetingFact],
        languageCode: String
    ) async throws -> ParticipantSummary
    func synthesizeFinal(
        title: String?,
        chunkResults: [ChunkExtractionResult],
        markersContext: String,
        languageCode: String
    ) async throws -> MeetingReport
    func synthesizeFinal(
        title: String?,
        chunkResults: [ChunkExtractionResult],
        participantSummaries: [ParticipantSummary],
        markersContext: String,
        languageCode: String,
        longMeeting: Bool
    ) async throws -> MeetingReport
}

extension MeetingSummarizerBackend {
    func extractChunk(
        text: String,
        markersContext: String,
        title: String?,
        participants: [String],
        previousContext: String?,
        languageCode: String
    ) async throws -> ChunkExtractionResult {
        try await extractChunk(text: text, markersContext: markersContext, languageCode: languageCode)
    }

    func synthesizeParticipant(
        name: String,
        isConfirmed: Bool,
        facts: [MeetingFact],
        languageCode: String
    ) async throws -> ParticipantSummary {
        MeetingReportFieldSanitizer.deterministicParticipantSummary(
            name: name,
            isConfirmed: isConfirmed,
            facts: facts
        )
    }

    func synthesizeFinal(
        title: String?,
        chunkResults: [ChunkExtractionResult],
        participantSummaries: [ParticipantSummary],
        markersContext: String,
        languageCode: String,
        longMeeting: Bool
    ) async throws -> MeetingReport {
        try await synthesizeFinal(
            title: title,
            chunkResults: chunkResults,
            markersContext: markersContext,
            languageCode: languageCode
        )
    }
}

/// Deterministic hygiene utilities preventing placeholder leaks (`non spécifié`, `N/A`),
/// call-logistics noise, hallucinated facts, and task suffix pollution.
enum MeetingReportFieldSanitizer {
    private static let placeholderTokens: Set<String> = [
        "", "non specifie", "non precise", "non assigne", "non defini", "non mentionne",
        "non indique", "inconnu", "inconnue", "aucun", "aucune", "pas de date", "sans date",
        "sans echeance", "personne", "unknown", "unspecified", "not specified", "not mentioned",
        "unassigned", "none", "n/a", "na", "null", "nil", "tbd", "no owner", "no date",
        "no especificado", "sin especificar", "desconocido", "ninguno",
        "nicht angegeben", "unbekannt", "keiner", "keine",
        "non specificato", "sconosciuto", "nessuno",
        "nao especificado", "desconhecido", "nenhum"
    ]

    private static let trailingPlaceholderPatterns: [String] = [
        #"\s*[\(\[]\s*(?:non\s+sp[ée]cifi[ée]|non\s+pr[ée]cis[ée]|non\s+assign[ée]|inconnu[e]?|unknown|unspecified|not\s+specified|unassigned|n/a|none|no\s+especificado|nicht\s+angegeben|non\s+specificato|n[ãa]o\s+especificado)\s*[\)\]]"#,
    ]

    private static let logisticsPhrases: [String] = [
        "relancer mon navigateur", "recuperer un navigateur", "redemarrer mon navigateur",
        "tu m'entends", "vous m'entendez", "can you hear me", "partager mon ecran",
        "je vois ton ecran", "share my screen", "recording interrupted", "enregistrement interrompu"
    ]

    static func cleanOptionalField(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'()[]")))
        guard !trimmed.isEmpty else { return nil }
        let folded = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr"))
        if placeholderTokens.contains(folded) {
            return nil
        }
        return trimmed
    }

    private static let genericSpeakerPrefixes: [String] = [
        "locuteur", "speaker", "intervenant", "participant", "interlocuteur",
        "interlocutor", "sprecher", "teilnehmer", "interlocutore", "oratore",
        "falante", "palestrante", "participante"
    ]

    static func cleanTaskText(_ raw: String, owner: String?, dueDate: String?) -> String {
        var result = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var changed = true
        var guardRounds = 0
        while changed && guardRounds < 6 {
            changed = false
            guardRounds += 1
            let before = result
            for pattern in trailingPlaceholderPatterns {
                if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                    let range = NSRange(result.startIndex..<result.endIndex, in: result)
                    result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "")
                }
            }
            if let owner, !owner.isEmpty {
                let escaped = NSRegularExpression.escapedPattern(for: owner)
                if let regex = try? NSRegularExpression(pattern: #"\s*[\(\[]\s*\#(escaped)\s*[\)\]]\s*$"#, options: [.caseInsensitive]) {
                    let range = NSRange(result.startIndex..<result.endIndex, in: result)
                    result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "")
                }
            }
            if let dueDate, !dueDate.isEmpty {
                let escaped = NSRegularExpression.escapedPattern(for: dueDate)
                if let regex = try? NSRegularExpression(pattern: #"\s*[\(\[]\s*\#(escaped)\s*[\)\]]\s*$"#, options: [.caseInsensitive]) {
                    let range = NSRange(result.startIndex..<result.endIndex, in: result)
                    result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "")
                }
            }
            result = result.trimmingCharacters(in: .whitespacesAndNewlines)
            if result != before { changed = true }
        }
        // Reject tasks consisting exclusively of a placeholder token (e.g. "Non spécifié", "N/A").
        return cleanOptionalField(result) ?? ""
    }

    static func cleanSummaryText(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if !isTechnicalLogisticsNoise(trimmed) { return trimmed }
        let sentences = trimmed
            .components(separatedBy: CharacterSet(charactersIn: ".!?"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !isTechnicalLogisticsNoise($0) }
        guard !sentences.isEmpty else { return "" }
        return sentences.joined(separator: ". ") + "."
    }

    static func isTechnicalLogisticsNoise(_ text: String) -> Bool {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr"))
        return logisticsPhrases.contains { folded.contains($0) }
    }

    static func isGenericSpeakerLabel(_ raw: String) -> Bool {
        let key = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr"))
        guard !key.isEmpty else { return true }
        if genericSpeakerPrefixes.contains(where: { key == $0 || key.hasPrefix($0 + " ") }) {
            return true
        }
        if key.hasPrefix("s"), key.count >= 2, Int(key.dropFirst()) != nil {
            return true
        }
        return false
    }

    /// Maps an extracted speaker label to a declared/confirmed participant.
    /// Only exact (case/diacritic-insensitive) or unique silent-H (`Adrien` -> `Hadrien`) matches are marked `isConfirmed = true`.
    /// Single-edit fuzzy matches (`count >= 5`) and undeclared/generic labels remain `isConfirmed = false` ("to confirm").
    static func canonicalizeSpeaker(
        _ raw: String?,
        declaredParticipants: [String],
        confirmedLabels: [String] = []
    ) -> (name: String, isConfirmed: Bool)? {
        guard let cleaned = cleanOptionalField(raw) else { return nil }
        let key = cleaned.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr"))

        let allConfirmed = declaredParticipants + confirmedLabels
        for participant in allConfirmed {
            let pKey = participant.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr"))
            if key == pKey {
                return (participant, !isGenericSpeakerLabel(participant))
            }
        }

        // Silent-H exact match (e.g. Adrien <-> Hadrien) confirmed ONLY when unambiguous.
        if key.count >= 4 {
            let silentHMatches = declaredParticipants.filter { participant in
                let pKey = participant.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr"))
                guard pKey.count >= 4 else { return false }
                return (pKey.hasPrefix("h") && String(pKey.dropFirst()) == key)
                    || (key.hasPrefix("h") && String(key.dropFirst()) == pKey)
            }
            if silentHMatches.count == 1 {
                return (silentHMatches[0], true)
            }
        }

        // Edit-distance-1 match on longer names (>= 5 chars) maps canonically but stays unconfirmed ("to confirm")
        // so pairs like Julie/Julien or Louis/Louise are never falsely confirmed.
        if key.count >= 5 {
            let fuzzyMatches = declaredParticipants.filter { participant in
                let pKey = participant.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr"))
                guard pKey.count >= 5, abs(key.count - pKey.count) <= 1 else { return false }
                return levenshteinDistance(key, pKey) == 1
            }
            if fuzzyMatches.count == 1 {
                return (fuzzyMatches[0], false)
            }
        }

        if isGenericSpeakerLabel(cleaned) {
            return (cleaned, false)
        }
        // Undeclared names extracted from prose stay unconfirmed when declared participants are known.
        let confirmedByDefault = allConfirmed.isEmpty
        return (cleaned, confirmedByDefault)
    }

    private static let negationTokens: Set<String> = [
        "pas", "jamais", "aucun", "aucune", "refuse", "refusee", "rejete", "rejetee",
        "not", "never", "rejected", "declined", "cancelled", "canceled",
        "nicht", "niemals", "abgelehnt",
        "nunca", "rechazado", "rechazada",
        "rifiutato", "rifiutata",
        "nao", "recusado", "recusada"
    ]

    /// Grounding check against the source chunk supporting both spaced Latin scripts and spaceless CJK scripts,
    /// plus clause/window-scoped negation-polarity verification on BOTH `quote` and optional extracted `claimText`.
    /// Avoids false positives on French month `"mai"`, `"de plus"`, or English possessives (`Ryan's`).
    static func isQuoteGrounded(
        _ quote: String?,
        in chunkText: String,
        requireNonEmpty: Bool = false,
        claimText: String? = nil,
        languageCode: String? = nil
    ) -> Bool {
        guard let quote = cleanOptionalField(quote) else { return !requireNonEmpty }
        let normQuote = normalizedComparisonText(quote)
        let normChunk = normalizedComparisonText(chunkText)
        guard !normQuote.isEmpty else { return !requireNonEmpty }

        func localPolarityMatches(in localWindow: String) -> Bool {
            let srcNeg = containsNegation(localWindow, languageCode: languageCode)
            let qNeg = containsNegation(quote, languageCode: languageCode)
            if qNeg != srcNeg { return false }
            if let claimText = cleanOptionalField(claimText) {
                let claimNeg = containsNegation(claimText, languageCode: languageCode)
                if claimNeg != srcNeg { return false }
            }
            return true
        }

        // Split on clause boundaries (not just sentence ends) so negation in an unrelated clause does not reject a verbatim quote.
        let clauses = chunkText
            .components(separatedBy: CharacterSet(charactersIn: ".!?\n;,:"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        // Fast exact substring pass (handles verbatim quotes AND CJK/Japanese/Chinese without spaces).
        if normChunk.contains(normQuote) {
            if let matchingClause = clauses.first(where: { normalizedComparisonText($0).contains(normQuote) }) {
                return localPolarityMatches(in: matchingClause)
            }
            // Quote spanned a comma/colon: inspect a tight +/-6-word window around the match in normChunk.
            if let window = localWordWindow(around: normQuote, in: chunkText, radiusWords: 6) {
                return localPolarityMatches(in: window)
            }
            return true
        }

        let qTokens = significantTokens(in: quote)
        guard !qTokens.isEmpty else {
            return normQuote.count >= 2 && normChunk.contains(normQuote)
        }
        let qSet = Set(qTokens)
        var bestClause: String? = nil
        var bestOverlap = 0.0
        for clause in clauses {
            let cTokens = Set(significantTokens(in: clause))
            guard !cTokens.isEmpty else { continue }
            let overlap = Double(qSet.intersection(cTokens).count) / Double(qSet.count)
            if overlap > bestOverlap {
                bestOverlap = overlap
                bestClause = clause
            }
        }
        if let bestClause, bestOverlap >= 0.55 {
            return localPolarityMatches(in: bestClause)
        }
        let chunkTokens = Set(significantTokens(in: chunkText))
        let matched = qTokens.filter { chunkTokens.contains($0) }.count
        guard Double(matched) / Double(qTokens.count) >= 0.55 else { return false }
        if let bestClause {
            return localPolarityMatches(in: bestClause)
        }
        return true
    }

    private static func localWordWindow(around normNeedle: String, in haystack: String, radiusWords: Int) -> String? {
        let rawWords = haystack.split(whereSeparator: \.isWhitespace).map(String.init)
        let needleWords = normNeedle.split(separator: " ").map(String.init)
        guard !rawWords.isEmpty, !needleWords.isEmpty, needleWords.count <= rawWords.count else { return nil }
        let normWords = rawWords.map { normalizedComparisonText($0) }
        for start in 0...(normWords.count - needleWords.count) {
            var allMatch = true
            for k in 0..<needleWords.count {
                if !normWords[start + k].contains(needleWords[k]) {
                    allMatch = false
                    break
                }
            }
            if allMatch {
                let lo = max(0, start - radiusWords)
                let hi = min(rawWords.count, start + needleWords.count + radiusWords)
                return rawWords[lo..<hi].joined(separator: " ")
            }
        }
        return nil
    }

    private static func containsNegation(_ text: String, languageCode: String? = nil) -> Bool {
        let folded = text
            .replacingOccurrences(of: "’", with: "'")
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr"))
        let fullRange = NSRange(folded.startIndex..<folded.endIndex, in: folded)
        // Word-initial French `n'` (`n'est`, `n'a`, `n'ont`) and English `n't` (`don't`, `isn't`); never matches `Ryan's` or `John's`.
        let contractionPatterns = [
            #"(?:^|[^a-z0-9])n'[a-z]"#,
            #"[a-z]+n't(?:$|[^a-z0-9])"#,
            #"(?:^|[^a-z0-9])(?:ne|n'[a-z]+)\b[^.!?;]{0,24}\bplus(?:$|[^a-z0-9])"#
        ]
        for pattern in contractionPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               regex.firstMatch(in: folded, range: fullRange) != nil {
                return true
            }
        }
        let words = folded.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        if words.contains(where: { negationTokens.contains($0) }) {
            return true
        }
        let lang = languageCode?.prefix(2).lowercased()
        if lang == "it", words.contains(where: { $0 == "non" || $0 == "mai" }) {
            return true
        }
        if lang == "es" || lang == "en", words.contains("no") {
            return true
        }
        return false
    }

    /// Finds the best matching source segment timestamp inside a chunk for a given quote or fact text.
    static func locateTimestamp(
        forQuote quote: String?,
        fallbackText: String,
        in spans: [ChunkSegmentSpan]
    ) -> Double? {
        guard !spans.isEmpty else { return nil }
        if spans.count == 1 { return spans[0].timestamp }

        if let q = cleanOptionalField(quote) {
            let normQ = normalizedComparisonText(q)
            if !normQ.isEmpty {
                for span in spans where normalizedComparisonText(span.text).contains(normQ) {
                    return span.timestamp
                }
            }
            let qTokens = Set(significantTokens(in: q))
            if !qTokens.isEmpty {
                var bestScore = 0.0
                var bestTS: Double?
                for span in spans {
                    let sTokens = Set(significantTokens(in: span.text))
                    guard !sTokens.isEmpty else { continue }
                    let overlap = Double(qTokens.intersection(sTokens).count) / Double(qTokens.count)
                    if overlap > bestScore {
                        bestScore = overlap
                        bestTS = span.timestamp
                    }
                }
                if bestScore >= 0.45, let bestTS {
                    return bestTS
                }
            }
        }

        let fTokens = Set(significantTokens(in: fallbackText))
        guard !fTokens.isEmpty else { return spans[0].timestamp }
        var bestScore = 0.0
        var bestTS: Double?
        for span in spans {
            let sTokens = Set(significantTokens(in: span.text))
            guard !sTokens.isEmpty else { continue }
            let overlap = Double(fTokens.intersection(sTokens).count) / Double(fTokens.count)
            if overlap > bestScore {
                bestScore = overlap
                bestTS = span.timestamp
            }
        }
        return bestScore >= 0.35 ? bestTS : spans[0].timestamp
    }

    private static func normalizedComparisonText(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func significantTokens(in text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 }
    }

    private static func levenshteinDistance(_ a: String, _ b: String) -> Int {
        let s = Array(a)
        let t = Array(b)
        if s.isEmpty { return t.count }
        if t.isEmpty { return s.count }
        var prev = Array(0...t.count)
        var curr = Array(repeating: 0, count: t.count + 1)
        for i in 1...s.count {
            curr[0] = i
            for j in 1...t.count {
                let cost = s[i - 1] == t[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        return prev[t.count]
    }

    static func deterministicParticipantSummary(
        name: String,
        isConfirmed: Bool,
        facts: [MeetingFact]
    ) -> ParticipantSummary {
        var achievements: [String] = []
        var objectives: [String] = []
        var commitments: [String] = []
        var topics: [String] = []
        var seen = Set<String>()

        for fact in facts {
            let text = fact.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let key = "\(fact.kind.rawValue)|\(text.lowercased())"
            guard seen.insert(key).inserted else { continue }
            switch fact.kind {
            case .achievement:
                achievements.append(text)
            case .objective:
                objectives.append(text)
            case .commitment:
                if let due = fact.dueDate, !due.isEmpty {
                    commitments.append("\(text) (\(due))")
                } else {
                    commitments.append(text)
                }
            case .decision, .recommendation, .topic:
                topics.append(text)
            }
        }

        let summaryPieces = Array((achievements.prefix(2) + objectives.prefix(2) + commitments.prefix(2) + topics.prefix(2)).prefix(3))
        return ParticipantSummary(
            name: name,
            isConfirmed: isConfirmed,
            summary: summaryPieces.joined(separator: " "),
            achievements: Array(achievements.prefix(6)),
            objectives: Array(objectives.prefix(6)),
            commitments: Array(commitments.prefix(6))
        )
    }
}

@available(iOS 26.0, *)
@Generable
private struct GenerableMeetingFact {
    @Guide(description: "Exactly one of: achievement, objective, commitment, decision, recommendation, topic")
    var kind: String

    @Guide(description: "Speaker name only if clearly established in the excerpt or speaker label; otherwise empty string \"\"")
    var speaker: String

    @Guide(description: "For commitment only: person explicitly responsible for executing the action, or empty string \"\" if not explicitly stated")
    var owner: String

    @Guide(description: "Concise factual statement without speaker or date parentheses; exclude call glitches or browser restarts")
    var text: String

    @Guide(description: "Explicit date or deadline if stated in the excerpt, otherwise empty string \"\"")
    var dueDate: String

    @Guide(description: "Short 3 to 8 word verbatim quote from the excerpt supporting this fact (required for commitment and decision)")
    var evidenceQuote: String
}

@available(iOS 26.0, *)
@Generable
private struct GenerableChunkExtraction {
    @Guide(description: "Speakers actively speaking in this excerpt (empty list if uncertain)")
    var activeSpeakers: [String]

    @Guide(description: "Factual summary of this excerpt in 2 to 3 sentences, preserving who spoke when known")
    var summary: String

    @Guide(description: "Structured facts from this excerpt (maximum 6): separate past achievements, future objectives, concrete commitments, decisions, recommendations, and key topics")
    var facts: [GenerableMeetingFact]
}

@available(iOS 26.0, *)
@Generable
private struct GenerableParticipantSummary {
    @Guide(description: "Concise 2 to 3 sentence summary of this participant's review, priorities, and next steps")
    var summary: String

    @Guide(description: "Past accomplishments or milestones already completed by this participant (maximum 5)")
    var achievements: [String]

    @Guide(description: "Future objectives or priorities expressed by this participant (maximum 5)")
    var objectives: [String]

    @Guide(description: "Concrete upcoming commitments or dated next steps for this participant (maximum 5)")
    var commitments: [String]
}

@available(iOS 26.0, *)
@Generable
private struct GenerableGlobalSynthesis {
    @Guide(description: "Neutral, factual executive summary covering every active participant, main themes, conclusions, and next steps")
    var executiveSummary: String

    @Guide(description: "Deduplicated key factual points covered across the whole meeting (maximum 10)")
    var keyPoints: [String]

    @Guide(description: "Only confirmed collective decisions actually agreed upon (empty list if none)")
    var decisions: [String]

    @Guide(description: "Shared advice or key recommendations discussed (maximum 6, empty list if none)")
    var recommendations: [String]
}

/// On-device Apple FoundationModels backend for structured meeting minutes (100% local, zero cloud).
/// Uses Apple's official `.permissiveContentTransformations` guardrails designed for transforming
/// and summarizing user-supplied transcripts without false-positive chat refusals.
@available(iOS 26.0, *)
actor AppleFoundationMeetingBackend: MeetingSummarizerBackend {
    private nonisolated static func makeModel() -> SystemLanguageModel {
        SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
    }

    nonisolated static func mapFoundationError(_ error: Error) -> Error {
        if error is MeetingReportError || error is CancellationError {
            return error
        }
        // Check NSError + NSUnderlyingErrorKey chain FIRST so Apple Intelligence safety/asset daemon
        // failures (notably `com.apple.SensitiveContentAnalysisML` code 15) are recognized as
        // `.transientBackend` even when wrapped inside `LanguageModelSession.GenerationError`.
        var cursor: NSError? = error as NSError
        var depth = 0
        while let nsErr = cursor, depth < 6 {
            let domain = nsErr.domain.lowercased()
            if domain.contains("sensitivecontentanalysis")
                || domain.contains("unifiedassetframework")
                || domain.contains("generativeerror")
                || domain.contains("modelcatalog") {
                return MeetingReportError.transientBackend(error.localizedDescription)
            }
            cursor = nsErr.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        let rawDesc = "\(error) \(error.localizedDescription)".lowercased()
        if rawDesc.contains("sensitivecontentanalysis") || rawDesc.contains("unifiedassetframework") {
            return MeetingReportError.transientBackend(error.localizedDescription)
        }
        // Native iOS 26 LanguageModelSession.GenerationError mapping.
        if let genErr = error as? LanguageModelSession.GenerationError {
            switch genErr {
            case .guardrailViolation, .refusal:
                return MeetingReportError.safetyFiltered
            case .exceededContextWindowSize, .decodingFailure:
                return MeetingReportError.contextExceeded
            case .rateLimited, .concurrentRequests:
                return MeetingReportError.rateLimited
            case .assetsUnavailable:
                return MeetingReportError.transientBackend(genErr.localizedDescription)
            case .unsupportedGuide, .unsupportedLanguageOrLocale:
                return MeetingReportError.modelUnavailable(genErr.localizedDescription)
            @unknown default:
                break
            }
        }
        if #available(iOS 27.0, *), let lmErr = error as? LanguageModelError {
            switch lmErr {
            case .guardrailViolation, .refusal:
                return MeetingReportError.safetyFiltered
            case .contextSizeExceeded:
                return MeetingReportError.contextExceeded
            case .rateLimited, .timeout:
                return MeetingReportError.rateLimited
            default:
                break
            }
        }
        if rawDesc.contains("guardrail") || rawDesc.contains("safety") || rawDesc.contains("refusal") {
            return MeetingReportError.safetyFiltered
        }
        if rawDesc.contains("context") && rawDesc.contains("exceed") {
            return MeetingReportError.contextExceeded
        }
        if (rawDesc.contains("rate") && rawDesc.contains("limit")) || rawDesc.contains("throttl") || rawDesc.contains("timeout") || rawDesc.contains("concurrent") {
            return MeetingReportError.rateLimited
        }
        return error
    }

    nonisolated func availability(for languageCode: String) -> ContextRefinerAvailability {
        let model = Self.makeModel()
        switch model.availability {
        case .available:
            if model.supportsLocale(Locale(identifier: languageCode)) {
                return .available
            }
            return .unavailable(L10n.tr("error.ai.unsupported_locale", languageCode.uppercased()))
        case .unavailable:
            return .unavailable(L10n.tr("error.ai.unavailable"))
        @unknown default:
            return .unavailable(L10n.tr("error.ai.unavailable"))
        }
    }

    func extractChunk(
        text: String,
        markersContext: String,
        languageCode: String
    ) async throws -> ChunkExtractionResult {
        try await extractChunk(
            text: text,
            markersContext: markersContext,
            title: nil,
            participants: [],
            previousContext: nil,
            languageCode: languageCode
        )
    }

    private final class HardTimeoutRaceBox<T: Sendable>: Sendable {
        struct State: Sendable {
            var resolved = false
            var opFinished = false
            var countedAsInFlight = false
            var opTask: Task<Void, Never>?
            var timerTask: Task<Void, Never>?
            var resume: (@Sendable (Result<T, Error>) -> Void)?
        }
        let lock = OSAllocatedUnfairLock(initialState: State())
    }

    private static let stuckInferenceCallsLock = OSAllocatedUnfairLock(initialState: 0)

    /// Hard-deadline race using two unstructured tasks and a single-resume continuation so that even
    /// if the underlying FoundationModels daemon ignores cooperative cancellation, the caller always
    /// regains control at `timeoutSeconds` instead of deadlocking `withThrowingTaskGroup`.
    static func runWithHardTimeout<T: Sendable>(
        timeoutSeconds: Double,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let currentStuck = stuckInferenceCallsLock.withLock { $0 }
        guard currentStuck < 2 else {
            throw MeetingReportError.inferenceStalled
        }

        let box = HardTimeoutRaceBox<T>()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                let resumedOnce = OSAllocatedUnfairLock(initialState: false)
                @Sendable func resolve(_ result: Result<T, Error>) {
                    let canResume = resumedOnce.withLock { flag -> Bool in
                        if flag { return false }
                        flag = true
                        return true
                    }
                    if canResume {
                        continuation.resume(with: result)
                    }
                }

                let alreadyResolved = box.lock.withLock { s -> Bool in
                    if s.resolved { return true }
                    s.resume = resolve
                    return false
                }
                if alreadyResolved || Task.isCancelled {
                    box.lock.withLock { s in
                        s.resolved = true
                        s.resume = nil
                    }
                    resolve(.failure(CancellationError()))
                    return
                }

                let opTask = Task {
                    let shouldSkip = box.lock.withLock { s -> Bool in
                        if s.resolved || Task.isCancelled {
                            s.opFinished = true
                            if s.countedAsInFlight {
                                s.countedAsInFlight = false
                                stuckInferenceCallsLock.withLock { $0 = max(0, $0 - 1) }
                            }
                            return true
                        }
                        return false
                    }
                    if shouldSkip { return }

                    let outcome: Result<T, Error>
                    do {
                        outcome = .success(try await operation())
                    } catch {
                        outcome = .failure(error)
                    }

                    let (timerToCancel, handler) = box.lock.withLock { s -> (Task<Void, Never>?, (@Sendable (Result<T, Error>) -> Void)?) in
                        s.opTask = nil
                        s.opFinished = true
                        if s.resolved {
                            if s.countedAsInFlight {
                                s.countedAsInFlight = false
                                stuckInferenceCallsLock.withLock { $0 = max(0, $0 - 1) }
                            }
                            return (nil, nil)
                        }
                        s.resolved = true
                        let t = s.timerTask
                        s.timerTask = nil
                        let h = s.resume
                        s.resume = nil
                        return (t, h)
                    }
                    timerToCancel?.cancel()
                    handler?(outcome)
                }

                let timerTask = Task {
                    do {
                        try await Task.sleep(for: .seconds(timeoutSeconds))
                    } catch {
                        return
                    }
                    let (opToCancel, handler) = box.lock.withLock { s -> (Task<Void, Never>?, (@Sendable (Result<T, Error>) -> Void)?) in
                        s.timerTask = nil
                        if s.resolved { return (nil, nil) }
                        s.resolved = true
                        if !s.opFinished && !s.countedAsInFlight {
                            s.countedAsInFlight = true
                            stuckInferenceCallsLock.withLock { $0 += 1 }
                        }
                        let o = s.opTask
                        let h = s.resume
                        s.resume = nil
                        return (o, h)
                    }
                    opToCancel?.cancel()
                    handler?(.failure(MeetingReportError.timedOut))
                }

                let cancelBoth = box.lock.withLock { s -> Bool in
                    if s.resolved {
                        if !s.opFinished && !s.countedAsInFlight {
                            s.countedAsInFlight = true
                            stuckInferenceCallsLock.withLock { $0 += 1 }
                        }
                        return true
                    }
                    s.opTask = opTask
                    s.timerTask = timerTask
                    return false
                }
                if cancelBoth {
                    opTask.cancel()
                    timerTask.cancel()
                }
            }
        } onCancel: {
            let (opToCancel, timerToCancel, handler) = box.lock.withLock { s -> (Task<Void, Never>?, Task<Void, Never>?, (@Sendable (Result<T, Error>) -> Void)?) in
                let o = s.opTask
                let t = s.timerTask
                s.timerTask = nil
                if s.resolved { return (o, t, nil) }
                s.resolved = true
                if o != nil && !s.opFinished && !s.countedAsInFlight {
                    s.countedAsInFlight = true
                    stuckInferenceCallsLock.withLock { $0 += 1 }
                }
                let h = s.resume
                s.resume = nil
                return (o, t, h)
            }
            opToCancel?.cancel()
            timerToCancel?.cancel()
            handler?(.failure(CancellationError()))
        }
    }

    private nonisolated static func respondWithTimeout<T: Generable & Sendable>(
        model: SystemLanguageModel,
        instructions: String,
        prompt: String,
        generating type: T.Type,
        timeoutSeconds: Double = 75.0
    ) async throws -> T {
        try await runWithHardTimeout(timeoutSeconds: timeoutSeconds) {
            let session = LanguageModelSession(model: model, instructions: instructions)
            let options = GenerationOptions(samplingMode: .greedy, temperature: 0.0)
            let response = try await session.respond(to: prompt, generating: type, options: options)
            return response.content
        }
    }

    func extractChunk(
        text: String,
        markersContext: String,
        title: String?,
        participants: [String],
        previousContext: String?,
        languageCode: String
    ) async throws -> ChunkExtractionResult {
        let model = Self.makeModel()
        guard model.isAvailable else {
            throw MeetingReportError.modelUnavailable(L10n.tr("error.ai.unavailable"))
        }

        let langName = DictationLanguage.displayName(forCode: languageCode)
        var instructions = """
        Extract factual meeting items strictly in \(langName). Multi-language/multi-speaker transcripts allowed.
        Rules:
        - kind: "achievement" (past completed, NEVER "commitment"), "objective" (future goal), "commitment" (concrete upcoming action), "decision" (agreed), "recommendation" (advice), "topic" (discussion point).
        - speaker vs owner: preserve who spoke; set owner ONLY when someone is explicitly responsible for a commitment.
        - Never invent names/dates; leave unknown fields "" (never "non spécifié", "inconnu", "unknown", "N/A").
        - Ignore mic checks, browser restarts, call glitches, or interruptions. No parenthetical speaker/date inside text.
        """
        if !participants.isEmpty {
            let cappedParticipants = String(participants.joined(separator: ", ").prefix(400))
            instructions += "\n- Known participants: \(cappedParticipants)."
        }

        var prompt = ""
        if let title, !title.isEmpty {
            prompt += "Meeting title: \(String(title.prefix(120)))\n"
        }
        if let previousContext, !previousContext.isEmpty {
            prompt += "Previous excerpt context: \(String(previousContext.prefix(140)))\n"
        }
        prompt += "\nMeeting transcript excerpt:\n\(text)"
        if !markersContext.isEmpty {
            prompt += "\n\nUser markers:\n\(String(markersContext.prefix(350)))"
        }

        let content: GenerableChunkExtraction
        do {
            content = try await Self.respondWithTimeout(
                model: model,
                instructions: instructions,
                prompt: prompt,
                generating: GenerableChunkExtraction.self
            )
        } catch {
            throw Self.mapFoundationError(error)
        }

        var facts: [MeetingFact] = []
        var keyPoints: [String] = []
        var decisions: [String] = []
        var actions: [MeetingAction] = []

        for rawFact in content.facts {
            let kind = MeetingFactKind(rawNormalized: rawFact.kind)
            let speakerCanon = MeetingReportFieldSanitizer.canonicalizeSpeaker(
                rawFact.speaker,
                declaredParticipants: participants
            )
            let ownerCanon = MeetingReportFieldSanitizer.canonicalizeSpeaker(
                rawFact.owner,
                declaredParticipants: participants
            )
            let speaker = speakerCanon?.name
            let explicitOwner = ownerCanon?.name
            let dueDate = MeetingReportFieldSanitizer.cleanOptionalField(rawFact.dueDate)
            let cleanedText = MeetingReportFieldSanitizer.cleanTaskText(rawFact.text, owner: explicitOwner ?? speaker, dueDate: dueDate)
            guard !cleanedText.isEmpty,
                  !MeetingReportFieldSanitizer.isTechnicalLogisticsNoise(cleanedText) else {
                continue
            }
            let quote = MeetingReportFieldSanitizer.cleanOptionalField(rawFact.evidenceQuote)
            let requireQuote = (kind == .commitment || kind == .decision)
            let claimForPolarity = requireQuote ? cleanedText : nil
            guard MeetingReportFieldSanitizer.isQuoteGrounded(
                quote,
                in: text,
                requireNonEmpty: requireQuote,
                claimText: claimForPolarity,
                languageCode: languageCode
            ) else {
                continue
            }
            // Never silently rewrite an unconfirmed fuzzy action owner ("Julie" -> "Julien") into a confirmed owner!
            let safeActionOwner: String? = {
                guard let ownerCanon else { return nil }
                if ownerCanon.isConfirmed {
                    return ownerCanon.name
                }
                let rawCleaned = MeetingReportFieldSanitizer.cleanOptionalField(rawFact.owner)
                if let rawCleaned, !MeetingReportFieldSanitizer.isGenericSpeakerLabel(rawCleaned) {
                    return rawCleaned
                }
                return nil
            }()
            let fact = MeetingFact(
                kind: kind,
                speaker: speaker,
                speakerConfirmed: speakerCanon?.isConfirmed ?? false,
                owner: kind == .commitment ? safeActionOwner : nil,
                ownerConfirmed: kind == .commitment ? (ownerCanon?.isConfirmed ?? false) : false,
                text: cleanedText,
                dueDate: dueDate,
                evidenceQuote: quote,
                timestamp: nil
            )
            facts.append(fact)

            switch kind {
            case .commitment:
                actions.append(MeetingAction(
                    task: cleanedText,
                    owner: safeActionOwner,
                    dueDate: dueDate,
                    evidenceQuote: quote,
                    timestamp: nil
                ))
            case .decision:
                decisions.append(cleanedText)
            case .achievement, .objective, .recommendation, .topic:
                keyPoints.append(cleanedText)
            }
        }

        let cleanedSpeakers = Self.cleanList(
            content.activeSpeakers.compactMap {
                MeetingReportFieldSanitizer.canonicalizeSpeaker($0, declaredParticipants: participants)?.name
            }
        )

        return ChunkExtractionResult(
            summary: MeetingReportFieldSanitizer.cleanSummaryText(content.summary),
            keyPoints: Self.cleanList(keyPoints),
            decisions: Self.cleanList(decisions),
            actions: Self.cleanActions(actions),
            facts: facts,
            activeSpeakers: cleanedSpeakers
        )
    }

    func synthesizeParticipant(
        name: String,
        isConfirmed: Bool,
        facts: [MeetingFact],
        languageCode: String
    ) async throws -> ParticipantSummary {
        let fallback = MeetingReportFieldSanitizer.deterministicParticipantSummary(
            name: name,
            isConfirmed: isConfirmed,
            facts: facts
        )
        // Small fact sets (<= 3) are already crisp & lossless deterministically; reserve LLM rewrite for rich participants.
        guard facts.count >= 4 else { return fallback }

        let model = Self.makeModel()
        guard model.isAvailable else { return fallback }

        let langName = DictationLanguage.displayName(forCode: languageCode)
        let instructions = """
        You write a concise, faithful individual participant section for meeting minutes strictly in \(langName).
        Strict rules:
        - Synthesize ONLY the facts attributed to \(name). Never invent facts or borrow another participant's items.
        - Keep achievements (past), objectives (future goals), and commitments (concrete dated actions) cleanly separated.
        - Preserve explicit dates and deadlines accurately.
        - Never include placeholder strings like "non spécifié" or "N/A".
        """

        var digest = "Participant: \(name)\n\n"
        // Prioritize commitments/decisions/achievements/objectives in round-robin order so late facts are never starved.
        let orderedBuckets: [[MeetingFact]] = [
            facts.filter { $0.kind == .commitment },
            facts.filter { $0.kind == .achievement },
            facts.filter { $0.kind == .objective },
            facts.filter { $0.kind == .decision || $0.kind == .recommendation },
            facts.filter { $0.kind == .topic }
        ]
        var interleaved: [MeetingFact] = []
        let maxLen = orderedBuckets.map(\.count).max() ?? 0
        for row in 0..<maxLen {
            for bucket in orderedBuckets where row < bucket.count {
                interleaved.append(bucket[row])
            }
        }
        for fact in interleaved {
            let due = fact.dueDate.map { " [date: \($0)]" } ?? ""
            let line = "- [\(fact.kind.rawValue)] \(fact.text)\(due)\n"
            if digest.count + line.count > 2400 { break }
            digest += line
        }

        do {
            let c = try await Self.respondWithTimeout(
                model: model,
                instructions: instructions,
                prompt: digest,
                generating: GenerableParticipantSummary.self
            )
            let summary = MeetingReportFieldSanitizer.cleanSummaryText(c.summary)
            return ParticipantSummary(
                name: name,
                isConfirmed: isConfirmed,
                summary: summary.isEmpty ? fallback.summary : summary,
                achievements: Self.cleanList(c.achievements),
                objectives: Self.cleanList(c.objectives),
                commitments: Self.cleanList(c.commitments)
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let mapped = Self.mapFoundationError(error)
            if let reportErr = mapped as? MeetingReportError {
                switch reportErr {
                case .rateLimited, .inferenceStalled, .transientBackend:
                    throw reportErr
                default:
                    break
                }
            }
            return fallback
        }
    }

    func synthesizeFinal(
        title: String?,
        chunkResults: [ChunkExtractionResult],
        markersContext: String,
        languageCode: String
    ) async throws -> MeetingReport {
        try await synthesizeFinal(
            title: title,
            chunkResults: chunkResults,
            participantSummaries: [],
            markersContext: markersContext,
            languageCode: languageCode,
            longMeeting: false
        )
    }

    func synthesizeFinal(
        title: String?,
        chunkResults: [ChunkExtractionResult],
        participantSummaries: [ParticipantSummary],
        markersContext: String,
        languageCode: String,
        longMeeting: Bool
    ) async throws -> MeetingReport {
        if chunkResults.count == 1 && participantSummaries.isEmpty, let only = chunkResults.first {
            return MeetingReport(
                executiveSummary: only.summary,
                keyPoints: only.keyPoints,
                decisions: only.decisions,
                actions: only.actions
            )
        }

        let model = Self.makeModel()
        guard model.isAvailable else {
            throw MeetingReportError.modelUnavailable(L10n.tr("error.ai.unavailable"))
        }

        let langName = DictationLanguage.displayName(forCode: languageCode)
        let sentenceBudget = longMeeting ? "5 to 8 clear sentences" : "3 to 5 clear sentences"
        let instructions = """
        You write the executive overview of structured meeting minutes strictly in \(langName).
        Strict rules:
        - Cover every active participant represented in the digest without dropping anyone.
        - Write the executive summary in \(sentenceBudget).
        - Deduplicate key points, decisions, and shared recommendations without inventing any facts.
        - Preserve exact chronology: do not turn past accomplishments into future actions.
        """

        var digest = ""
        if let title, !title.isEmpty {
            digest += "Title: \(String(title.prefix(120)))\n\n"
        }
        // Dedicated, separate character budgets so participants overview and block summaries never crowd each other out.
        if !participantSummaries.isEmpty {
            var pSection = "Participants overview:\n"
            let perParticipantCap = max(120, 1100 / max(1, participantSummaries.count))
            for p in participantSummaries {
                let compactSum = String(p.summary.prefix(perParticipantCap))
                let block = "- \(p.name): \(compactSum)\n"
                if pSection.count + block.count <= 1150 {
                    pSection += block
                }
            }
            digest += pSection + "\n"
        }
        var blocksSection = ""
        let blocksBudget = participantSummaries.isEmpty ? 2800 : 1900
        // Allocate per-block share proportionally so every reduced block is represented instead of dropping trailing blocks.
        let perBlockBudget = max(180, (blocksBudget / max(1, chunkResults.count)) - 24)
        let summaryCap = max(100, min(500, perBlockBudget * 55 / 100))
        let detailsCap = max(60, perBlockBudget - summaryCap - 40)
        for (idx, chunk) in chunkResults.enumerated() {
            var entry = "--- Block \(idx + 1) ---\n"
            if !chunk.activeSpeakers.isEmpty {
                entry += "Speakers: \(chunk.activeSpeakers.prefix(6).joined(separator: ", "))\n"
            }
            entry += "Summary: \(String(chunk.summary.prefix(summaryCap)))\n"
            if !chunk.keyPoints.isEmpty {
                let pts = String(chunk.keyPoints.prefix(4).joined(separator: " ; ").prefix(detailsCap))
                entry += "Points: \(pts)\n"
            }
            if !chunk.decisions.isEmpty {
                let decs = String(chunk.decisions.prefix(3).joined(separator: " ; ").prefix(detailsCap))
                entry += "Decisions: \(decs)\n"
            }
            entry += "\n"
            blocksSection += entry
        }
        digest += blocksSection
        if !markersContext.isEmpty {
            digest += "Markers:\n\(String(markersContext.prefix(300)))\n"
        }

        let content: GenerableGlobalSynthesis
        do {
            content = try await Self.respondWithTimeout(
                model: model,
                instructions: instructions,
                prompt: digest,
                generating: GenerableGlobalSynthesis.self
            )
        } catch {
            throw Self.mapFoundationError(error)
        }

        // Keep actions and grounded decisions strictly sourced from typed Swift extractions (never re-introduce ungrounded LLM decisions).
        let combinedActions = Self.cleanActions(chunkResults.flatMap(\.actions))
        let extractedDecisions = Self.cleanList(chunkResults.flatMap(\.decisions))
        let combinedRecommendations = Self.cleanList(content.recommendations)

        return MeetingReport(
            executiveSummary: MeetingReportFieldSanitizer.cleanSummaryText(content.executiveSummary),
            keyPoints: Self.cleanList(content.keyPoints),
            decisions: extractedDecisions,
            actions: combinedActions,
            participantsSummary: participantSummaries.isEmpty ? nil : participantSummaries,
            recommendations: combinedRecommendations.isEmpty ? nil : combinedRecommendations
        )
    }

    private static func cleanList(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in items {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !MeetingReportFieldSanitizer.isTechnicalLogisticsNoise(trimmed) else { continue }
            let key = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr"))
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    private static func cleanActions(_ items: [MeetingAction]) -> [MeetingAction] {
        var seen = Set<String>()
        var result: [MeetingAction] = []
        for item in items {
            let owner = MeetingReportFieldSanitizer.cleanOptionalField(item.owner)
            let due = MeetingReportFieldSanitizer.cleanOptionalField(item.dueDate)
            let task = MeetingReportFieldSanitizer.cleanTaskText(item.task, owner: owner, dueDate: due)
            guard !task.isEmpty,
                  !MeetingReportFieldSanitizer.isTechnicalLogisticsNoise(task) else { continue }
            let key = "\(task.lowercased())|\((owner ?? "").lowercased())|\((due ?? "").lowercased())"
            guard seen.insert(key).inserted else { continue }
            result.append(MeetingAction(
                id: item.id,
                task: task,
                owner: owner,
                dueDate: due,
                isCompleted: item.isCompleted,
                evidenceQuote: item.evidenceQuote,
                timestamp: item.timestamp
            ))
        }
        return result
    }
}

/// Fact-preserving hierarchical meeting report generator.
/// Uses Swift as the lossless fact ledger (preserving every participant's achievements, objectives,
/// dated commitments, decisions, and timestamps) while keeping each Apple FoundationModels prompt
/// comfortably inside iOS 26's 4,096-token window.
final class MeetingReportGenerator: Sendable {
    private let backend: any MeetingSummarizerBackend
    private let maxChunkCharacters: Int
    private let maxReductionFanIn: Int
    private let maxReductionDigestCharacters: Int
    private let retryBaseDelayMilliseconds: UInt64
    private let isForegroundCheck: @Sendable () async -> Bool

    init(
        backend: (any MeetingSummarizerBackend)? = nil,
        maxChunkCharacters: Int = 2600,
        maxReductionFanIn: Int = 6,
        maxReductionDigestCharacters: Int = 3000,
        retryBaseDelayMilliseconds: UInt64 = 2000,
        isForegroundCheck: (@Sendable () async -> Bool)? = nil
    ) {
        if let backend {
            self.backend = backend
        } else {
            self.backend = AppleFoundationMeetingBackend()
        }
        self.maxChunkCharacters = max(400, maxChunkCharacters)
        self.maxReductionFanIn = max(2, maxReductionFanIn)
        self.maxReductionDigestCharacters = max(1200, maxReductionDigestCharacters)
        self.retryBaseDelayMilliseconds = retryBaseDelayMilliseconds
        self.isForegroundCheck = isForegroundCheck ?? {
            await MainActor.run { UIApplication.shared.applicationState == .active }
        }
    }

    func availability(for languageCode: String) -> ContextRefinerAvailability {
        backend.availability(for: languageCode)
    }

    /// Splits a transcript cleanly on paragraph / sentence / word boundaries without cutting mid-word.
    static func splitIntoChunks(_ text: String, maxCharacters: Int = 2600) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard trimmed.count > maxCharacters else { return [trimmed] }

        let paragraphs = trimmed
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var units: [String] = []
        for para in paragraphs {
            if para.count <= maxCharacters {
                units.append(para)
            } else {
                var current = ""
                let words = para.split(whereSeparator: \.isWhitespace).map(String.init)
                for word in words {
                    if current.isEmpty {
                        current = word
                    } else if current.count + 1 + word.count <= maxCharacters {
                        current += " " + word
                        if ".?!".contains(word.last ?? " ") && current.count >= maxCharacters * 3 / 4 {
                            units.append(current)
                            current = ""
                        }
                    } else {
                        units.append(current)
                        current = word
                    }
                }
                if !current.isEmpty {
                    units.append(current)
                }
            }
        }

        var chunks: [String] = []
        var buffer = ""
        for unit in units {
            if buffer.isEmpty {
                buffer = unit
            } else if buffer.count + 2 + unit.count <= maxCharacters {
                buffer += "\n\n" + unit
            } else {
                chunks.append(buffer)
                buffer = unit
            }
        }
        if !buffer.isEmpty {
            chunks.append(buffer)
        }
        return chunks
    }

    /// Builds chunks scoped to their local time window, excluding system/interruption segments
    /// and formatting diarized speaker tags (`[MM:SS · Name]`) directly into the chunk text.
    static func buildTimedChunks(
        segments: [MeetingSegment]?,
        markers: [MeetingMarker],
        fallbackTranscript: String,
        maxCharacters: Int = 2600
    ) -> [TimedTranscriptChunk] {
        let rawSegments = segments ?? []
        let validSegments = rawSegments
            .filter(\.isSpeech)
            .map { seg -> MeetingSegment in
                MeetingSegment(
                    id: seg.id,
                    timestamp: seg.timestamp,
                    endTimestamp: seg.endTimestamp,
                    text: seg.text.trimmingCharacters(in: .whitespacesAndNewlines),
                    languageCode: seg.languageCode,
                    kind: .speech,
                    speakerID: seg.speakerID,
                    speakerName: seg.speakerName
                )
            }
            .filter { !$0.text.isEmpty }
            .sorted { $0.timestamp < $1.timestamp }

        // Distinguish "no segments recorded" (use fallbackTranscript) from "segments existed but ALL were system interruptions" (return empty!).
        if !rawSegments.isEmpty && validSegments.isEmpty {
            return []
        }

        guard !validSegments.isEmpty else {
            let allMarkers = formatMarkers(markers)
            return splitIntoChunks(fallbackTranscript, maxCharacters: maxCharacters).map {
                TimedTranscriptChunk(text: $0, startTime: nil, endTime: nil, markersContext: allMarkers)
            }
        }

        let hasAnySpeakerLabels = validSegments.contains { $0.displaySpeakerLabel != nil }

        struct ExpandedPiece {
            let timestamp: Double
            let endTimestamp: Double?
            let text: String
            let rawText: String
            let speakerLabel: String?
        }

        var expanded: [ExpandedPiece] = []
        for seg in validSegments {
            let label = seg.displaySpeakerLabel
            let prefix = hasAnySpeakerLabels && label != nil
                ? "[\(DurationFormatter.clock(seg.timestamp)) · \(label!)] "
                : ""
            let effectiveLimit = max(200, maxCharacters - prefix.count)
            if seg.text.count <= effectiveLimit {
                expanded.append(ExpandedPiece(
                    timestamp: seg.timestamp,
                    endTimestamp: seg.endTimestamp,
                    text: prefix + seg.text,
                    rawText: seg.text,
                    speakerLabel: label
                ))
            } else {
                for piece in splitIntoChunks(seg.text, maxCharacters: effectiveLimit) {
                    expanded.append(ExpandedPiece(
                        timestamp: seg.timestamp,
                        endTimestamp: seg.endTimestamp,
                        text: prefix + piece,
                        rawText: piece,
                        speakerLabel: label
                    ))
                }
            }
        }

        struct RawBucket {
            var text: String
            let startTime: Double
            var lastSegmentTime: Double
            var speakers: [String]
            var spans: [ChunkSegmentSpan]
            var hasUnlabeledSpeech: Bool
        }

        var buckets: [RawBucket] = []
        for item in expanded {
            let span = ChunkSegmentSpan(timestamp: item.timestamp, endTimestamp: item.endTimestamp, text: item.rawText)
            if var current = buckets.last, current.text.count + 2 + item.text.count <= maxCharacters {
                current.text += "\n\n" + item.text
                current.lastSegmentTime = max(current.lastSegmentTime, item.endTimestamp ?? item.timestamp)
                current.spans.append(span)
                if let sp = item.speakerLabel {
                    if !current.speakers.contains(sp) { current.speakers.append(sp) }
                } else {
                    current.hasUnlabeledSpeech = true
                }
                buckets[buckets.count - 1] = current
            } else {
                buckets.append(RawBucket(
                    text: item.text,
                    startTime: item.timestamp,
                    lastSegmentTime: item.endTimestamp ?? item.timestamp,
                    speakers: item.speakerLabel.map { [$0] } ?? [],
                    spans: [span],
                    hasUnlabeledSpeech: item.speakerLabel == nil
                ))
            }
        }

        return buckets.enumerated().map { idx, bucket in
            let nextStart = (idx + 1 < buckets.count) ? buckets[idx + 1].startTime : (bucket.lastSegmentTime + 60.0)
            let endTime = max(bucket.lastSegmentTime, nextStart)
            let lowerBound = bucket.startTime - 30.0
            let upperBound = endTime + 30.0
            let scoped = markers.filter { $0.timestamp >= lowerBound && $0.timestamp <= upperBound }
            return TimedTranscriptChunk(
                text: bucket.text,
                startTime: bucket.startTime,
                endTime: endTime,
                markersContext: formatMarkers(scoped),
                speakerLabels: bucket.speakers,
                segmentSpans: bucket.spans,
                hasUnlabeledSpeech: bucket.hasUnlabeledSpeech
            )
        }
    }

    private static func formatMarkers(_ markers: [MeetingMarker], maxCharacters: Int = 600) -> String {
        guard !markers.isEmpty else { return "" }
        var out = ""
        for marker in markers.sorted(by: { $0.timestamp < $1.timestamp }) {
            let line = "\(DurationFormatter.clock(marker.timestamp)) : \(marker.label)"
            if out.isEmpty {
                out = line
            } else if out.count + 1 + line.count <= maxCharacters {
                out += "\n" + line
            } else {
                break
            }
        }
        return out
    }

    func generate(
        title: String?,
        transcript: String,
        markers: [MeetingMarker],
        languageCode: String,
        onProgress: @escaping @Sendable (Int, Int) async -> Void
    ) async throws -> MeetingReport {
        let result = try await generateWithCoverage(
            title: title,
            transcript: transcript,
            segments: nil,
            markers: markers,
            languageCode: languageCode,
            onProgress: onProgress
        )
        return result.report
    }

    func generateWithCoverage(
        title: String?,
        transcript: String,
        segments: [MeetingSegment]? = nil,
        markers: [MeetingMarker],
        participants: [String] = [],
        template: MeetingReportTemplate = .auto,
        audioDurationSeconds: Double = 0,
        languageCode: String,
        checkpointStore: MeetingReportCheckpointStore? = nil,
        checkpointRecordID: UUID? = nil,
        checkpointRunToken: UUID? = nil,
        allowCheckpointResume: Bool = true,
        sourceRevision: Int = 0,
        onBaselineReady: (@Sendable (Int, Int) async -> Void)? = nil,
        onProgress: @escaping @Sendable (Int, Int) async -> Void
    ) async throws -> MeetingReportGenerationResult {
        // Adaptive chunk sizing for multi-hour meetings (~3,200 chars stays well below Apple's 300M
        // safety classifier token ceiling even for dense French text while cutting chunk count significantly).
        let speechCharCount: Int = {
            if let segs = segments, !segs.isEmpty {
                return segs.filter(\.isSpeech).reduce(0) { $0 + $1.text.count }
            }
            return transcript.count
        }()
        let isLongTranscript = speechCharCount >= 20_000
        let effectiveChunkCharacters = (maxChunkCharacters == 2600 && isLongTranscript) ? 3_200 : maxChunkCharacters
        let effectiveFanIn = (maxReductionFanIn == 6 && isLongTranscript) ? 8 : maxReductionFanIn

        let timedChunks = Self.buildTimedChunks(
            segments: segments,
            markers: markers,
            fallbackTranscript: transcript,
            maxCharacters: effectiveChunkCharacters
        )
        guard !timedChunks.isEmpty else {
            throw MeetingReportError.emptyTranscript
        }
        if case .unavailable(let reason) = backend.availability(for: languageCode) {
            throw MeetingReportError.modelUnavailable(reason)
        }

        let usedDiarization = (segments ?? []).contains { $0.speakerID != nil || $0.speakerName != nil }
        let declaredParticipants = participants
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let diarizedLabels = Array(Set((segments ?? []).compactMap(\.displaySpeakerLabel))).sorted()
        let knownSpeakers = Array(Set(declaredParticipants + diarizedLabels)).sorted()

        let compactMarkersSummary = Self.formatMarkers(markers, maxCharacters: 450)
        let extraReductionSteps = Self.estimatedReductionSteps(
            chunkCount: timedChunks.count,
            fanIn: effectiveFanIn
        )
        let estimatedSpeakerSteps = template == .standard ? 0 : min(knownSpeakers.count, 12)
        // Reserve 1 final unit for global synthesis + persistence so progress never sits at 100% mid-work.
        var totalSteps = timedChunks.count > 1
            ? timedChunks.count + estimatedSpeakerSteps + extraReductionSteps + 1
            : 1

        let chunkSignature = MeetingReportCheckpointStore.chunkSignature(
            chunks: timedChunks,
            template: template,
            languageCode: languageCode,
            participants: declaredParticipants
        )

        var extractions: [ChunkExtractionResult] = []
        var allFacts: [MeetingFact] = []
        var restoredParticipants: [ParticipantSummary] = []
        var sawSafetyFilter = false
        var leafProcessed = 0
        var leafSkipped = 0
        var consecutiveTransientSkips = 0
        var deterministicFallbackCount = 0
        var previousSummaryHint: String? = nil
        var startChunkIndex = 0

        // Resume from durable disk checkpoint ONLY when allowed and structurally valid for this exact input.
        if allowCheckpointResume, let checkpointStore, let checkpointRecordID,
           let cp = checkpointStore.load(
               recordID: checkpointRecordID,
               expectedRevision: sourceRevision,
               expectedSignature: chunkSignature,
               expectedTotalChunks: timedChunks.count,
               runToken: checkpointRunToken
           ) {
            extractions = cp.extractions
            allFacts = cp.allFacts
            restoredParticipants = cp.participantSummaries
            leafProcessed = cp.leafProcessed
            leafSkipped = cp.leafSkipped
            sawSafetyFilter = cp.sawSafetyFilter
            consecutiveTransientSkips = cp.consecutiveTransientSkips
            deterministicFallbackCount = cp.deterministicFallbacks
            previousSummaryHint = cp.previousSummaryHint
            startChunkIndex = min(cp.nextChunkIndex, timedChunks.count)
        }

        var completedSteps = startChunkIndex + restoredParticipants.count
        if timedChunks.count > 1 {
            totalSteps = max(totalSteps, completedSteps + 1)
        }
        await onBaselineReady?(completedSteps, totalSteps)
        await onProgress(completedSteps, totalSteps)

        func persistCheckpoint(nextChunkIndex: Int, participantsSoFar: [ParticipantSummary]) throws {
            try Task.checkCancellation()
            guard let checkpointStore, let checkpointRecordID, timedChunks.count > 1 else { return }
            let cp = MeetingReportCheckpoint(
                schemaVersion: MeetingReportCheckpoint.currentSchemaVersion,
                recordID: checkpointRecordID,
                sourceRevision: sourceRevision,
                languageCode: languageCode,
                template: template,
                chunkSignature: chunkSignature,
                totalChunks: timedChunks.count,
                nextChunkIndex: nextChunkIndex,
                extractions: extractions,
                allFacts: allFacts,
                participantSummaries: participantsSoFar,
                leafProcessed: leafProcessed,
                leafSkipped: leafSkipped,
                sawSafetyFilter: sawSafetyFilter,
                consecutiveTransientSkips: consecutiveTransientSkips,
                deterministicFallbacks: deterministicFallbackCount,
                previousSummaryHint: previousSummaryHint,
                updatedAt: Date()
            )
            _ = checkpointStore.save(cp, runToken: checkpointRunToken)
        }

        for chunkIdx in startChunkIndex..<timedChunks.count {
            let chunk = timedChunks[chunkIdx]
            try Task.checkCancellation()

            let chunkParticipants = knownSpeakers.isEmpty ? chunk.speakerLabels : knownSpeakers
            let outcome = try await extractChunkResilient(
                text: chunk.text,
                markersContext: chunk.markersContext,
                title: title,
                participants: chunkParticipants,
                previousContext: previousSummaryHint,
                languageCode: languageCode,
                depth: 0,
                sawSafetyFilter: &sawSafetyFilter
            )
            // Guard against systemic foreground outage skipping every remaining chunk and destroying the checkpoint:
            // track transient-backend skips independently of prior safetyFilter flags and persist across resume.
            if outcome.results.isEmpty && outcome.hadTransientSkip {
                consecutiveTransientSkips += 1
                if consecutiveTransientSkips >= 3 {
                    throw MeetingReportError.transientBackend(L10n.tr("error.meeting.rate_limited"))
                }
            } else if !outcome.results.isEmpty {
                consecutiveTransientSkips = 0
            }

            // Stamp segment-exact timestamp onto facts & actions.
            // Fill fact.speaker from singleChunkSpeaker ONLY if every speech segment in the chunk belonged to that speaker,
            // and NEVER auto-assign singleChunkSpeaker as action.owner (a speaker may mention someone else's task).
            let singleChunkSpeaker = (chunk.speakerLabels.count == 1 && !chunk.hasUnlabeledSpeech) ? chunk.speakerLabels.first : nil
            for extracted in outcome.results {
                let stampedFacts = extracted.facts.map { fact -> MeetingFact in
                    let usedChunkFallback = fact.speaker == nil && singleChunkSpeaker != nil
                    let resolvedSpeaker = fact.speaker ?? singleChunkSpeaker
                    let resolvedConfirmed = usedChunkFallback
                        ? !(singleChunkSpeaker.map(MeetingReportFieldSanitizer.isGenericSpeakerLabel) ?? true)
                        : fact.speakerConfirmed
                    let resolvedTS = fact.timestamp
                        ?? MeetingReportFieldSanitizer.locateTimestamp(
                            forQuote: fact.evidenceQuote,
                            fallbackText: fact.text,
                            in: chunk.segmentSpans
                        )
                        ?? chunk.startTime
                    return MeetingFact(
                        kind: fact.kind,
                        speaker: resolvedSpeaker,
                        speakerConfirmed: resolvedConfirmed,
                        owner: fact.owner,
                        ownerConfirmed: fact.ownerConfirmed,
                        text: fact.text,
                        dueDate: fact.dueDate,
                        evidenceQuote: fact.evidenceQuote,
                        timestamp: resolvedTS
                    )
                }
                let stampedActions = extracted.actions.map { action -> MeetingAction in
                    let resolvedTS = action.timestamp
                        ?? MeetingReportFieldSanitizer.locateTimestamp(
                            forQuote: action.evidenceQuote,
                            fallbackText: action.task,
                            in: chunk.segmentSpans
                        )
                        ?? chunk.startTime
                    return MeetingAction(
                        id: action.id,
                        task: action.task,
                        owner: action.owner,
                        dueDate: action.dueDate,
                        isCompleted: action.isCompleted,
                        evidenceQuote: action.evidenceQuote,
                        timestamp: resolvedTS
                    )
                }
                allFacts.append(contentsOf: stampedFacts)
                extractions.append(ChunkExtractionResult(
                    summary: extracted.summary,
                    keyPoints: extracted.keyPoints,
                    decisions: extracted.decisions,
                    actions: stampedActions,
                    facts: stampedFacts,
                    activeSpeakers: extracted.activeSpeakers.isEmpty ? chunk.speakerLabels : extracted.activeSpeakers
                ))
            }

            if let lastSum = outcome.results.last?.summary, !lastSum.isEmpty {
                let spkPrefix = outcome.results.last?.activeSpeakers.first.map { "[\($0)] " } ?? ""
                previousSummaryHint = String((spkPrefix + lastSum).prefix(140))
            }
            leafProcessed += outcome.processedCount
            leafSkipped += outcome.skippedCount

            // Persist atomic disk checkpoint AFTER chunk extraction completes, then report completed step.
            try persistCheckpoint(nextChunkIndex: chunkIdx + 1, participantsSoFar: restoredParticipants)
            if timedChunks.count > 1 {
                completedSteps = chunkIdx + 1
                await onProgress(min(completedSteps, max(1, totalSteps - 1)), totalSteps)
            }
        }

        guard !extractions.isEmpty else {
            if let checkpointStore, let checkpointRecordID {
                _ = checkpointStore.delete(recordID: checkpointRecordID, runToken: checkpointRunToken)
            }
            throw sawSafetyFilter ? MeetingReportError.safetyFiltered : MeetingReportError.emptyTranscript
        }

        let coverage = MeetingReportCoverage(
            processedBlocks: leafProcessed,
            totalBlocks: max(1, leafProcessed + leafSkipped),
            skippedBlocks: leafSkipped
        )

        // Build Swift Fact Ledger per speaker BEFORE global reduction so individual participants are never erased!
        let confirmedDiarizedNames = Array(Set((segments ?? []).compactMap { seg -> String? in
            guard let name = seg.speakerName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
            return name
        }))
        let (speakerBuckets, detectedSpeakerCount) = Self.groupFactsBySpeaker(
            facts: allFacts,
            declaredParticipants: declaredParticipants,
            confirmedLabels: confirmedDiarizedNames
        )

        let effectiveTemplate: MeetingReportTemplate = {
            switch template {
            case .standard: return .standard
            case .roundtable: return .roundtable
            case .auto:
                if detectedSpeakerCount >= 2 || usedDiarization || audioDurationSeconds >= 2100 {
                    return .roundtable
                }
                return .standard
            }
        }()

        let targetParticipants = effectiveTemplate == .roundtable ? Array(speakerBuckets.prefix(12)) : []
        var participantSummaries: [ParticipantSummary] = restoredParticipants
        if !targetParticipants.isEmpty {
            let existingByName = Set(participantSummaries.map {
                $0.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr"))
            })
            let remainingSpeakers = targetParticipants.filter {
                !existingByName.contains($0.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr")))
            }.count
            if timedChunks.count > 1 {
                totalSteps = max(totalSteps, completedSteps + remainingSpeakers + extraReductionSteps + 1)
            }

            for bucket in targetParticipants {
                let bucketKey = bucket.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr"))
                if existingByName.contains(bucketKey) {
                    continue
                }
                try Task.checkCancellation()
                let summary: ParticipantSummary
                do {
                    summary = try await withRateLimitRetry {
                        try await self.backend.synthesizeParticipant(
                            name: bucket.name,
                            isConfirmed: bucket.isConfirmed,
                            facts: bucket.facts,
                            languageCode: languageCode
                        )
                    }
                } catch MeetingReportError.transientBackend(let detail) {
                    guard await isForegroundCheck() else {
                        throw MeetingReportError.transientBackend(detail)
                    }
                    deterministicFallbackCount += 1
                    summary = MeetingReportFieldSanitizer.deterministicParticipantSummary(
                        name: bucket.name,
                        isConfirmed: bucket.isConfirmed,
                        facts: bucket.facts
                    )
                }
                try Task.checkCancellation()
                participantSummaries.append(summary)
                try persistCheckpoint(nextChunkIndex: timedChunks.count, participantsSoFar: participantSummaries)
                if timedChunks.count > 1 {
                    completedSteps += 1
                    await onProgress(min(completedSteps, max(1, totalSteps - 1)), totalSteps)
                }
            }
        }

        try Task.checkCancellation()

        // Multi-level recursive reduction ONLY for the global overview digest (facts & actions stay lossless in Swift!).
        let targetDigestBudget = participantSummaries.isEmpty
            ? maxReductionDigestCharacters
            : min(maxReductionDigestCharacters, 1850)
        let reduced = try await reduceChunkResultsHierarchically(
            title: title,
            chunkResults: extractions,
            languageCode: languageCode,
            fanIn: effectiveFanIn,
            targetDigestBudget: targetDigestBudget,
            currentStep: &completedSteps,
            totalSteps: &totalSteps,
            deterministicFallbacks: &deterministicFallbackCount,
            onProgress: onProgress
        )

        let isLongMeeting = audioDurationSeconds >= 2700 || timedChunks.count >= 12
        var finalReport: MeetingReport
        do {
            finalReport = try await withRateLimitRetry {
                try await self.backend.synthesizeFinal(
                    title: title,
                    chunkResults: reduced,
                    participantSummaries: participantSummaries,
                    markersContext: compactMarkersSummary,
                    languageCode: languageCode,
                    longMeeting: isLongMeeting
                )
            }
        } catch MeetingReportError.safetyFiltered, MeetingReportError.contextExceeded, MeetingReportError.timedOut {
            deterministicFallbackCount += 1
            finalReport = Self.mergeDeterministically(reduced, participantSummaries: participantSummaries, maxKeyPoints: isLongMeeting ? 12 : 8)
        } catch MeetingReportError.transientBackend(let detail) {
            guard await isForegroundCheck() else {
                throw MeetingReportError.transientBackend(detail)
            }
            deterministicFallbackCount += 1
            finalReport = Self.mergeDeterministically(reduced, participantSummaries: participantSummaries, maxKeyPoints: isLongMeeting ? 12 : 8)
        }

        // Guarantee lossless typed commitments, decisions, recommendations, and participant summaries from the Swift ledger.
        // Never re-introduce ungrounded LLM decisions when typed chunk extractions produced none.
        let extractedActions = Self.deduplicateActions(extractions.flatMap(\.actions))
        let ledgerActions = extractedActions.isEmpty ? Self.deduplicateActions(finalReport.actions) : extractedActions
        let factDecisions = Self.deduplicateStrings(allFacts.filter { $0.kind == .decision }.map(\.text))
        let chunkDecisions = Self.deduplicateStrings(extractions.flatMap(\.decisions))
        let ledgerDecisions: [String] = !factDecisions.isEmpty ? factDecisions : chunkDecisions
        let factRecommendations = Self.deduplicateStrings(allFacts.filter { $0.kind == .recommendation }.map(\.text))
        let finalRecommendations = Array((factRecommendations.isEmpty ? Self.deduplicateStrings(finalReport.recommendations ?? []) : factRecommendations).prefix(8))

        finalReport.actions = ledgerActions
        finalReport.decisions = ledgerDecisions
        finalReport.recommendations = finalRecommendations.isEmpty ? nil : finalRecommendations
        finalReport.participantsSummary = participantSummaries.isEmpty ? nil : participantSummaries
        finalReport.templateUsed = effectiveTemplate
        finalReport.diagnostics = MeetingReportDiagnostics(
            extractedBlocks: leafProcessed,
            skippedBlocks: leafSkipped,
            extractedFacts: allFacts.count,
            retainedFacts: ledgerActions.count + ledgerDecisions.count + finalRecommendations.count + finalReport.keyPoints.count,
            detectedSpeakers: detectedSpeakerCount,
            usedDiarization: usedDiarization,
            deterministicFallbacks: deterministicFallbackCount
        )

        // Note: Caller (`MeetingController`) deletes the checkpoint ONLY AFTER HistoryStore persists `finalReport`!
        await onProgress(totalSteps, totalSteps)
        return MeetingReportGenerationResult(report: finalReport, coverage: coverage)
    }

    private struct SpeakerFactBucket {
        let name: String
        let isConfirmed: Bool
        let facts: [MeetingFact]
    }

    private static func groupFactsBySpeaker(
        facts: [MeetingFact],
        declaredParticipants: [String],
        confirmedLabels: [String] = []
    ) -> (buckets: [SpeakerFactBucket], distinctNamedCount: Int) {
        var order: [String] = []
        var grouped: [String: (display: String, confirmed: Bool, facts: [MeetingFact])] = [:]
        var unattributed: [MeetingFact] = []

        for fact in facts {
            // Group commitments by explicit `owner` when present (so Alice assigning Bob a task lands on Bob's card!).
            let attributedPerson: String?
            let attributedConfirmed: Bool
            if fact.kind == .commitment, let explicitOwner = fact.owner, !explicitOwner.isEmpty {
                attributedPerson = explicitOwner
                attributedConfirmed = fact.ownerConfirmed
            } else {
                attributedPerson = fact.speaker
                attributedConfirmed = fact.speakerConfirmed
            }

            if let canonical = MeetingReportFieldSanitizer.canonicalizeSpeaker(
                attributedPerson,
                declaredParticipants: declaredParticipants,
                confirmedLabels: confirmedLabels
            ) {
                // Preserve prior fuzzy-match `isConfirmed == false` (never promote a previously fuzzy match on second pass!).
                let finalConfirmed = canonical.isConfirmed && attributedConfirmed
                let key = canonical.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr"))
                if grouped[key] == nil {
                    order.append(key)
                    grouped[key] = (canonical.name, finalConfirmed, [fact])
                } else {
                    grouped[key]!.facts.append(fact)
                    if finalConfirmed { grouped[key]!.confirmed = true }
                }
            } else {
                unattributed.append(fact)
            }
        }

        // Keep speakers with >= 2 facts (or declared/confirmed speakers with >= 1 fact) so fleeting mentioned names don't spawn bogus cards.
        let declaredKeys = Set((declaredParticipants + confirmedLabels).map {
            $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr"))
        })

        var buckets: [SpeakerFactBucket] = []
        for key in order {
            guard let entry = grouped[key] else { continue }
            if entry.facts.count >= 2 || declaredKeys.contains(key) {
                buckets.append(SpeakerFactBucket(name: entry.display, isConfirmed: entry.confirmed, facts: entry.facts))
            } else {
                unattributed.append(contentsOf: entry.facts)
            }
        }

        let distinctNamed = buckets.count
        if !buckets.isEmpty && unattributed.count >= 3 {
            buckets.append(SpeakerFactBucket(
                name: L10n.tr("report.speaker.unidentified"),
                isConfirmed: false,
                facts: unattributed
            ))
        }
        return (buckets, distinctNamed)
    }

    private func reduceChunkResultsHierarchically(
        title: String?,
        chunkResults: [ChunkExtractionResult],
        languageCode: String,
        fanIn: Int,
        targetDigestBudget: Int,
        currentStep: inout Int,
        totalSteps: inout Int,
        deterministicFallbacks: inout Int,
        onProgress: @escaping @Sendable (Int, Int) async -> Void
    ) async throws -> [ChunkExtractionResult] {
        var current = chunkResults
        var round = 0

        while (current.count > fanIn || Self.estimatedDigestCharacters(for: current) > targetDigestBudget)
            && current.count > 1
            && round < 6 {
            round += 1
            let batches = Self.partitionForReduction(
                current,
                maxFanIn: fanIn,
                maxDigestChars: targetDigestBudget
            )
            guard batches.count < current.count else { break }
            totalSteps = max(totalSteps, currentStep + batches.count + 1)

            var nextLevel: [ChunkExtractionResult] = []
            for batch in batches {
                try Task.checkCancellation()

                if batch.count == 1, let only = batch.first {
                    nextLevel.append(only)
                    currentStep += 1
                    await onProgress(min(currentStep, max(1, totalSteps - 1)), totalSteps)
                    continue
                }
                let batchReport: MeetingReport
                do {
                    batchReport = try await withRateLimitRetry {
                        try await self.backend.synthesizeFinal(
                            title: title,
                            chunkResults: batch,
                            participantSummaries: [],
                            markersContext: "",
                            languageCode: languageCode,
                            longMeeting: false
                        )
                    }
                } catch MeetingReportError.safetyFiltered, MeetingReportError.contextExceeded, MeetingReportError.timedOut {
                    deterministicFallbacks += 1
                    batchReport = Self.mergeDeterministically(batch, participantSummaries: [], maxKeyPoints: 5)
                } catch MeetingReportError.transientBackend(let detail) {
                    guard await isForegroundCheck() else {
                        throw MeetingReportError.transientBackend(detail)
                    }
                    deterministicFallbacks += 1
                    batchReport = Self.mergeDeterministically(batch, participantSummaries: [], maxKeyPoints: 5)
                }
                let mergedSpeakers = Self.deduplicateStrings(batch.flatMap(\.activeSpeakers))
                // Bound reduced summary & points strictly so subsequent rounds always converge within budget.
                nextLevel.append(ChunkExtractionResult(
                    summary: String(batchReport.executiveSummary.prefix(500)),
                    keyPoints: Array(batchReport.keyPoints.prefix(5)),
                    decisions: Array(Self.deduplicateStrings(batch.flatMap(\.decisions)).prefix(6)),
                    actions: Self.deduplicateActions(batch.flatMap(\.actions)),
                    facts: [],
                    activeSpeakers: mergedSpeakers
                ))
                currentStep += 1
                await onProgress(min(currentStep, max(1, totalSteps - 1)), totalSteps)
            }
            current = nextLevel
        }

        return current
    }

    static func estimatedDigestCharacters(for chunks: [ChunkExtractionResult]) -> Int {
        chunks.reduce(0) { acc, chunk in
            acc + 50
                + min(500, chunk.summary.count)
                + chunk.keyPoints.prefix(4).reduce(0) { $0 + $1.count + 3 }
                + chunk.decisions.prefix(3).reduce(0) { $0 + $1.count + 3 }
        }
    }

    static func partitionForReduction(
        _ items: [ChunkExtractionResult],
        maxFanIn: Int,
        maxDigestChars: Int
    ) -> [[ChunkExtractionResult]] {
        var batches: [[ChunkExtractionResult]] = []
        var current: [ChunkExtractionResult] = []
        var currentChars = 0
        for item in items {
            let itemChars = estimatedDigestCharacters(for: [item])
            // Guarantee strict convergence: allow at least 2 items per batch when items.count >= 2 so reduction never stalls.
            let canSplit = current.count >= max(2, min(maxFanIn, 2))
            if canSplit && (current.count >= maxFanIn || currentChars + itemChars > maxDigestChars) {
                batches.append(current)
                current = [item]
                currentChars = itemChars
            } else {
                current.append(item)
                currentChars += itemChars
            }
        }
        if !current.isEmpty {
            batches.append(current)
        }
        return batches
    }

    private static func estimatedReductionSteps(chunkCount: Int, fanIn: Int) -> Int {
        guard chunkCount > fanIn else { return 0 }
        var steps = 0
        var n = chunkCount
        while n > fanIn {
            let next = Int(ceil(Double(n) / Double(fanIn)))
            steps += next
            if next >= n { break }
            n = next
        }
        return steps
    }

    private func withRateLimitRetry<T: Sendable>(
        maxAttempts: Int = 3,
        operation: () async throws -> T
    ) async throws -> T {
        var attempt = 0
        while true {
            do {
                return try await operation()
            } catch MeetingReportError.rateLimited {
                attempt += 1
                if attempt >= maxAttempts {
                    throw MeetingReportError.rateLimited
                }
                let delayMs = retryBaseDelayMilliseconds * UInt64(1 << (attempt - 1))
                try await Task.sleep(for: .milliseconds(Int64(delayMs)))
            } catch MeetingReportError.transientBackend(let detail) {
                attempt += 1
                if attempt >= maxAttempts {
                    throw MeetingReportError.transientBackend(detail)
                }
                let delayMs = retryBaseDelayMilliseconds * UInt64(1 << (attempt - 1))
                try await Task.sleep(for: .milliseconds(Int64(delayMs)))
            }
        }
    }

    /// Extracts one chunk with rate-limit/transient retry + recursive halving on context overflow, timeout, or isolated guardrail refusal.
    private func extractChunkResilient(
        text: String,
        markersContext: String,
        title: String?,
        participants: [String],
        previousContext: String?,
        languageCode: String,
        depth: Int,
        sawSafetyFilter: inout Bool
    ) async throws -> (results: [ChunkExtractionResult], processedCount: Int, skippedCount: Int, hadTransientSkip: Bool) {
        do {
            let res = try await withRateLimitRetry {
                try await self.backend.extractChunk(
                    text: text,
                    markersContext: markersContext,
                    title: title,
                    participants: participants,
                    previousContext: previousContext,
                    languageCode: languageCode
                )
            }
            return ([res], 1, 0, false)
        } catch MeetingReportError.transientBackend(let detail) {
            // First try halving dense/large blocks (even in background): dense French blocks can exceed
            // Apple's 300M safety classifier window (`SensitiveContentAnalysisML` code 15) while halves succeed cleanly!
            if depth < 1 && text.count >= 1400 {
                let subChunks = Self.splitIntoChunks(text, maxCharacters: max(600, text.count / 2))
                if subChunks.count > 1 {
                    var results: [ChunkExtractionResult] = []
                    var processed = 0
                    var skipped = 0
                    var hadTransient = false
                    for sub in subChunks {
                        try Task.checkCancellation()
                        let subOut = try await extractChunkResilient(
                            text: sub,
                            markersContext: markersContext,
                            title: title,
                            participants: participants,
                            previousContext: previousContext,
                            languageCode: languageCode,
                            depth: depth + 1,
                            sawSafetyFilter: &sawSafetyFilter
                        )
                        results.append(contentsOf: subOut.results)
                        processed += subOut.processedCount
                        skipped += subOut.skippedCount
                        hadTransient = hadTransient || subOut.hadTransientSkip
                    }
                    return (results, processed, skipped, hadTransient)
                }
            }
            // If even a small block fails while backgrounded, NEVER skip blocks: rethrow so MeetingController
            // pauses cleanly with the disk checkpoint intact and auto-resumes on foreground return!
            let isForeground = await isForegroundCheck()
            guard isForeground else {
                throw MeetingReportError.transientBackend(detail)
            }
            // In foreground on a small isolated sub-block, skip only this leaf (capped to 2 consecutive chunks by caller).
            return ([], 0, 1, true)
        } catch MeetingReportError.contextExceeded, MeetingReportError.timedOut {
            guard depth < 2, text.count >= 600 else { return ([], 0, 1, false) }
            let subChunks = Self.splitIntoChunks(text, maxCharacters: max(400, text.count / 2))
            guard subChunks.count > 1 else { return ([], 0, 1, false) }
            var results: [ChunkExtractionResult] = []
            var processed = 0
            var skipped = 0
            var hadTransient = false
            for sub in subChunks {
                try Task.checkCancellation()
                let subOut = try await extractChunkResilient(
                    text: sub,
                    markersContext: markersContext,
                    title: title,
                    participants: participants,
                    previousContext: previousContext,
                    languageCode: languageCode,
                    depth: depth + 1,
                    sawSafetyFilter: &sawSafetyFilter
                )
                results.append(contentsOf: subOut.results)
                processed += subOut.processedCount
                skipped += subOut.skippedCount
                hadTransient = hadTransient || subOut.hadTransientSkip
            }
            return (results, processed, skipped, hadTransient)
        } catch MeetingReportError.safetyFiltered {
            sawSafetyFilter = true
            guard depth < 1, text.count >= 900 else { return ([], 0, 1, false) }
            let subChunks = Self.splitIntoChunks(text, maxCharacters: max(450, text.count / 2))
            guard subChunks.count > 1 else { return ([], 0, 1, false) }
            var results: [ChunkExtractionResult] = []
            var processed = 0
            var skipped = 0
            var hadTransient = false
            for sub in subChunks {
                try Task.checkCancellation()
                let subOut = try await extractChunkResilient(
                    text: sub,
                    markersContext: markersContext,
                    title: title,
                    participants: participants,
                    previousContext: previousContext,
                    languageCode: languageCode,
                    depth: depth + 1,
                    sawSafetyFilter: &sawSafetyFilter
                )
                results.append(contentsOf: subOut.results)
                processed += subOut.processedCount
                skipped += subOut.skippedCount
                hadTransient = hadTransient || subOut.hadTransientSkip
            }
            return (results, processed, skipped, hadTransient)
        }
    }

    private static func deduplicateStrings(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in items {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !MeetingReportFieldSanitizer.isTechnicalLogisticsNoise(trimmed) else { continue }
            let key = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr"))
            if seen.insert(key).inserted {
                out.append(trimmed)
            }
        }
        return out
    }

    private static func deduplicateActions(_ items: [MeetingAction]) -> [MeetingAction] {
        var seen = Set<String>()
        var out: [MeetingAction] = []
        for item in items {
            let owner = MeetingReportFieldSanitizer.cleanOptionalField(item.owner)
            let due = MeetingReportFieldSanitizer.cleanOptionalField(item.dueDate)
            let task = MeetingReportFieldSanitizer.cleanTaskText(item.task, owner: owner, dueDate: due)
            guard !task.isEmpty,
                  !MeetingReportFieldSanitizer.isTechnicalLogisticsNoise(task) else { continue }
            let key = "\(task.lowercased())|\((owner ?? "").lowercased())|\((due ?? "").lowercased())"
            if seen.insert(key).inserted {
                out.append(MeetingAction(
                    id: item.id,
                    task: task,
                    owner: owner,
                    dueDate: due,
                    isCompleted: item.isCompleted,
                    evidenceQuote: item.evidenceQuote,
                    timestamp: item.timestamp
                ))
            }
        }
        return out
    }

    private static func mergeDeterministically(
        _ chunks: [ChunkExtractionResult],
        participantSummaries: [ParticipantSummary],
        maxKeyPoints: Int
    ) -> MeetingReport {
        let points = deduplicateStrings(chunks.flatMap(\.keyPoints))
        let decisions = deduplicateStrings(chunks.flatMap(\.decisions))
        let actions = deduplicateActions(chunks.flatMap(\.actions))

        let nonEmptySummaries = chunks.map(\.summary).filter { !$0.isEmpty }
        let selectedSummaries: [String]
        if nonEmptySummaries.count <= 3 {
            selectedSummaries = nonEmptySummaries
        } else {
            let midIndex = nonEmptySummaries.count / 2
            selectedSummaries = [
                nonEmptySummaries[0],
                nonEmptySummaries[midIndex],
                nonEmptySummaries[nonEmptySummaries.count - 1]
            ]
        }

        return MeetingReport(
            executiveSummary: selectedSummaries.joined(separator: " "),
            keyPoints: Array(points.prefix(maxKeyPoints)),
            decisions: decisions,
            actions: actions,
            participantsSummary: participantSummaries.isEmpty ? nil : participantSummaries
        )
    }
}

/// Deterministic Markdown renderer for exporting a meeting report or dictation transcript.
enum MeetingMarkdownExporter {
    static func render(record: DictationRecord) -> String {
        var lines: [String] = []
        lines.append("# \(record.displayTitle)")
        lines.append("")
        let dateStr = record.createdAt.formatted(date: .long, time: .shortened)
        let langStr = DictationLanguage.displayName(forCode: record.languageCode)
        lines.append("- **\(L10n.tr("md.date"))**: \(dateStr)")
        lines.append("- **\(L10n.tr("md.duration"))**: \(record.formattedDuration)")
        lines.append("- **\(L10n.tr("md.language"))**: \(langStr)")
        if let participants = record.participants, !participants.isEmpty {
            lines.append("- **\(L10n.tr("report.section.participants"))**: \(participants.joined(separator: ", "))")
        }
        lines.append("")

        if let report = record.meetingReport {
            lines.append("## \(L10n.tr("report.section.summary"))")
            lines.append("")
            lines.append(report.executiveSummary.isEmpty ? L10n.tr("report.empty.summary") : report.executiveSummary)
            lines.append("")

            if let pSummaries = report.participantsSummary, !pSummaries.isEmpty {
                lines.append("## \(L10n.tr("report.section.participants"))")
                lines.append("")
                for p in pSummaries {
                    let suffix = p.isConfirmed ? "" : " (*\(L10n.tr("report.speaker.to_confirm"))*)"
                    lines.append("### \(p.name)\(suffix)")
                    lines.append("")
                    if !p.summary.isEmpty {
                        lines.append(p.summary)
                        lines.append("")
                    }
                    if !p.achievements.isEmpty {
                        lines.append("**\(L10n.tr("report.participant.achievements"))**")
                        for item in p.achievements { lines.append("- \(item)") }
                        lines.append("")
                    }
                    if !p.objectives.isEmpty {
                        lines.append("**\(L10n.tr("report.participant.objectives"))**")
                        for item in p.objectives { lines.append("- \(item)") }
                        lines.append("")
                    }
                    if !p.commitments.isEmpty {
                        lines.append("**\(L10n.tr("report.participant.commitments"))**")
                        for item in p.commitments { lines.append("- \(item)") }
                        lines.append("")
                    }
                }
            }

            lines.append("## \(L10n.tr("report.section.key_points"))")
            lines.append("")
            if report.keyPoints.isEmpty {
                lines.append(L10n.tr("report.empty.key_points"))
            } else {
                for point in report.keyPoints {
                    lines.append("- \(point)")
                }
            }
            lines.append("")

            if let recs = report.recommendations, !recs.isEmpty {
                lines.append("## \(L10n.tr("report.section.recommendations"))")
                lines.append("")
                for rec in recs {
                    lines.append("- \(rec)")
                }
                lines.append("")
            }

            lines.append("## \(L10n.tr("report.section.decisions"))")
            lines.append("")
            if report.decisions.isEmpty {
                lines.append(L10n.tr("report.empty.decisions"))
            } else {
                for decision in report.decisions {
                    lines.append("- \(decision)")
                }
            }
            lines.append("")

            lines.append("## \(L10n.tr("report.section.actions"))")
            lines.append("")
            if report.actions.isEmpty {
                lines.append(L10n.tr("report.empty.actions"))
            } else {
                for action in report.actions {
                    let check = action.isCompleted ? "x" : " "
                    let owner = action.owner ?? L10n.tr("report.action.unassigned")
                    let due = action.dueDate.map { L10n.tr("md.due_inline", $0) } ?? ""
                    let ts = action.timestamp.map { " `\(DurationFormatter.clock($0))`" } ?? ""
                    lines.append("- [\(check)] \(action.task) (*\(owner)*\(due))\(ts)")
                }
            }
            lines.append("")
        }

        if let markers = record.markers, !markers.isEmpty {
            lines.append("## \(L10n.tr("report.section.markers"))")
            lines.append("")
            for marker in markers {
                lines.append("- `\(DurationFormatter.clock(marker.timestamp))` \(marker.label)")
            }
            lines.append("")
        }

        if let translated = record.translatedText, !translated.isEmpty,
           let target = record.targetLanguageCode {
            lines.append("## \(L10n.tr("md.translation_heading", DictationLanguage.displayName(forCode: target)))")
            lines.append("")
            lines.append(translated)
            lines.append("")
        }

        lines.append("## \(L10n.tr("md.transcript"))")
        lines.append("")
        if let segments = record.segments, !segments.isEmpty {
            let distinctLangs = Set(segments.compactMap { $0.languageCode?.lowercased() })
            let showLangTag = distinctLangs.count > 1
            for seg in segments where seg.isSpeech {
                let clock = DurationFormatter.clock(seg.timestamp)
                var headerParts = [clock]
                if let spk = seg.displaySpeakerLabel {
                    headerParts.append(spk)
                }
                if showLangTag, let code = seg.languageCode?.uppercased(), !code.isEmpty {
                    headerParts.append(code)
                }
                lines.append("**[\(headerParts.joined(separator: " · "))]** \(seg.text)")
                lines.append("")
            }
        } else {
            lines.append(record.text)
            lines.append("")
        }

        return lines.joined(separator: "\n")
    }

    static func suggestedFilename(for record: DictationRecord) -> String {
        let safeName = record.displayTitle
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .prefix(50)
        return "\(safeName.isEmpty ? "Vokel" : String(safeName)).md"
    }

    static func writeTemporaryMarkdownFile(for record: DictationRecord) -> URL? {
        let content = render(record: record)
        let filename = suggestedFilename(for: record)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vokel-md-\(UUID().uuidString)", isDirectory: true)
        let url = dir.appendingPathComponent(filename)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }
}

/// Lazy Transferable wrapper so exporting Markdown only writes a temporary file when the user taps Share.
struct MarkdownExportItem: Transferable {
    let record: DictationRecord

    static var transferRepresentation: some TransferRepresentation {
        let mdType = UTType(filenameExtension: "md") ?? .plainText
        FileRepresentation(exportedContentType: mdType) { item in
            guard let url = MeetingMarkdownExporter.writeTemporaryMarkdownFile(for: item.record) else {
                throw CocoaError(.fileWriteUnknown)
            }
            return SentTransferredFile(url)
        }
    }
}
