import Foundation
import FoundationModels
import SwiftUI
import UniformTypeIdentifiers

enum MeetingReportError: LocalizedError, Equatable {
    case emptyTranscript
    case modelUnavailable(String)
    case safetyFiltered
    case contextExceeded

    var errorDescription: String? {
        switch self {
        case .emptyTranscript:
            return L10n.tr("error.meeting.empty_transcript")
        case .modelUnavailable(let reason):
            return reason
        case .safetyFiltered:
            return L10n.tr("error.meeting.safety_filtered")
        case .contextExceeded:
            return L10n.tr("error.meeting.safety_filtered")
        }
    }
}

struct ChunkExtractionResult: Sendable, Equatable {
    let summary: String
    let keyPoints: [String]
    let decisions: [String]
    let actions: [MeetingAction]
}

protocol MeetingSummarizerBackend: Sendable {
    func availability(for languageCode: String) -> ContextRefinerAvailability
    func extractChunk(
        text: String,
        markersContext: String,
        languageCode: String
    ) async throws -> ChunkExtractionResult
    func synthesizeFinal(
        title: String?,
        chunkResults: [ChunkExtractionResult],
        markersContext: String,
        languageCode: String
    ) async throws -> MeetingReport
}

@available(iOS 26.0, *)
@Generable
private struct GenerableMeetingAction {
    @Guide(description: "Concrete action item explicitly mentioned in the meeting")
    var task: String

    @Guide(description: "Owner name if explicitly mentioned in the meeting, otherwise empty string")
    var owner: String

    @Guide(description: "Due date if explicitly mentioned, otherwise empty string")
    var dueDate: String
}

@available(iOS 26.0, *)
@Generable
private struct GenerableChunkExtraction {
    @Guide(description: "Factual summary of this excerpt in 2 to 3 sentences")
    var summary: String

    @Guide(description: "Key factual points discussed in this excerpt (maximum 5)")
    var keyPoints: [String]

    @Guide(description: "Decisions actually made in this excerpt (empty list if none)")
    var decisions: [String]

    @Guide(description: "Explicitly mentioned action items (empty list if none)")
    var actions: [GenerableMeetingAction]
}

@available(iOS 26.0, *)
@Generable
private struct GenerableMeetingReport {
    @Guide(description: "Neutral, factual executive summary in 3 to 5 sentences covering topic, conclusions, and next steps")
    var executiveSummary: String

    @Guide(description: "Important key points covered during the meeting (maximum 8)")
    var keyPoints: [String]

    @Guide(description: "Only confirmed decisions actually agreed upon (empty list if none)")
    var decisions: [String]

    @Guide(description: "Explicitly assigned or mentioned action items (empty list if none)")
    var actions: [GenerableMeetingAction]
}

/// On-device Apple FoundationModels backend for structured meeting minutes (100% local, zero cloud).
/// Uses Apple's official `.permissiveContentTransformations` guardrails designed for transforming
/// and summarizing user-supplied transcripts without false-positive chat refusals.
@available(iOS 26.0, *)
actor AppleFoundationMeetingBackend: MeetingSummarizerBackend {
    private nonisolated static func makeModel() -> SystemLanguageModel {
        SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
    }

    private nonisolated static func mapFoundationError(_ error: Error) -> Error {
        if #available(iOS 27.0, *), let lmErr = error as? LanguageModelError {
            switch lmErr {
            case .guardrailViolation, .refusal:
                return MeetingReportError.safetyFiltered
            case .contextSizeExceeded:
                return MeetingReportError.contextExceeded
            default:
                return error
            }
        }
        let desc = "\(error) \(error.localizedDescription)".lowercased()
        if desc.contains("guardrail") || desc.contains("safety") || desc.contains("refusal") {
            return MeetingReportError.safetyFiltered
        }
        if desc.contains("context") && desc.contains("exceed") {
            return MeetingReportError.contextExceeded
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
        let model = Self.makeModel()
        guard model.isAvailable else {
            throw MeetingReportError.modelUnavailable(L10n.tr("error.ai.unavailable"))
        }

        let langName = DictationLanguage.displayName(forCode: languageCode)
        let instructions = """
        You write factual, neutral meeting notes strictly in \(langName).
        The transcript may contain multiple spoken languages (for example French, English, or Spanish).
        Strict rules:
        - Capture all facts, decisions, and actions across every spoken language, and write the output strictly in \(langName).
        - Never invent a fact, name, owner, or date.
        - Distinguish a mere idea from an actual decision made.
        - If an owner or due date was not stated, leave the field empty ("").
        - Keep writing concise and clear with zero filler.
        """
        let session = LanguageModelSession(model: model, instructions: instructions)
        var prompt = "Meeting transcript excerpt:\n\(text)"
        if !markersContext.isEmpty {
            prompt += "\n\nUser markers:\n\(markersContext)"
        }
        let options = GenerationOptions(samplingMode: .greedy, temperature: 0.0)
        let response: LanguageModelSession.Response<GenerableChunkExtraction>
        do {
            response = try await session.respond(to: prompt, generating: GenerableChunkExtraction.self, options: options)
        } catch {
            throw Self.mapFoundationError(error)
        }
        let content = response.content

        return ChunkExtractionResult(
            summary: content.summary.trimmingCharacters(in: .whitespacesAndNewlines),
            keyPoints: Self.cleanList(content.keyPoints),
            decisions: Self.cleanList(content.decisions),
            actions: Self.cleanActions(content.actions)
        )
    }

    func synthesizeFinal(
        title: String?,
        chunkResults: [ChunkExtractionResult],
        markersContext: String,
        languageCode: String
    ) async throws -> MeetingReport {
        if chunkResults.count == 1, let only = chunkResults.first {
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
        let instructions = """
        You synthesize extracted meeting notes into structured, factual, neutral minutes strictly in \(langName).
        Strict rules:
        - Deduplicate key points, decisions, and actions without inventing any facts.
        - Never invent an owner or due date: leave "" if unmentioned.
        - Keep the executive summary to 3 to 5 clear sentences.
        """

        var digest = ""
        if let title, !title.isEmpty {
            digest += "Title: \(title)\n\n"
        }
        for (idx, chunk) in chunkResults.enumerated() {
            digest += "--- Block \(idx + 1) ---\n"
            digest += "Summary: \(chunk.summary)\n"
            if !chunk.keyPoints.isEmpty {
                digest += "Key points: " + chunk.keyPoints.joined(separator: " ; ") + "\n"
            }
            if !chunk.decisions.isEmpty {
                digest += "Decisions: " + chunk.decisions.joined(separator: " ; ") + "\n"
            }
            if !chunk.actions.isEmpty {
                let acts = chunk.actions.map { a in
                    let who = a.owner.map { " (\($0))" } ?? ""
                    let due = a.dueDate.map { " [\($0)]" } ?? ""
                    return "\(a.task)\(who)\(due)"
                }
                digest += "Actions: " + acts.joined(separator: " ; ") + "\n"
            }
            digest += "\n"
        }
        if !markersContext.isEmpty {
            digest += "Markers: \(markersContext)\n"
        }

        let session = LanguageModelSession(model: model, instructions: instructions)
        let options = GenerationOptions(samplingMode: .greedy, temperature: 0.0)
        let response: LanguageModelSession.Response<GenerableMeetingReport>
        do {
            response = try await session.respond(to: digest, generating: GenerableMeetingReport.self, options: options)
        } catch {
            throw Self.mapFoundationError(error)
        }
        let content = response.content

        return MeetingReport(
            executiveSummary: content.executiveSummary.trimmingCharacters(in: .whitespacesAndNewlines),
            keyPoints: Self.cleanList(content.keyPoints),
            decisions: Self.cleanList(content.decisions),
            actions: Self.cleanActions(content.actions)
        )
    }

    private static func cleanList(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in items {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    private static func cleanActions(_ items: [GenerableMeetingAction]) -> [MeetingAction] {
        var seen = Set<String>()
        var result: [MeetingAction] = []
        for item in items {
            let task = item.task.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !task.isEmpty else { continue }
            let key = task.lowercased()
            guard seen.insert(key).inserted else { continue }
            let owner = item.owner.trimmingCharacters(in: .whitespacesAndNewlines)
            let due = item.dueDate.trimmingCharacters(in: .whitespacesAndNewlines)
            result.append(MeetingAction(
                task: task,
                owner: owner.isEmpty ? nil : owner,
                dueDate: due.isEmpty ? nil : due
            ))
        }
        return result
    }
}

/// Hierarchical chunked meeting report generator (handles short 2-minute and long 2-hour meetings cleanly).
final class MeetingReportGenerator: Sendable {
    private let backend: any MeetingSummarizerBackend
    private let maxChunkCharacters: Int

    init(
        backend: (any MeetingSummarizerBackend)? = nil,
        maxChunkCharacters: Int = 2800
    ) {
        if let backend {
            self.backend = backend
        } else {
            self.backend = AppleFoundationMeetingBackend()
        }
        self.maxChunkCharacters = max(400, maxChunkCharacters)
    }

    func availability(for languageCode: String) -> ContextRefinerAvailability {
        backend.availability(for: languageCode)
    }

    /// Splits a transcript cleanly on paragraph / sentence / word boundaries without cutting mid-word.
    static func splitIntoChunks(_ text: String, maxCharacters: Int = 2800) -> [String] {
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
                // Split overly long paragraph by sentences, then words if needed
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

    func generate(
        title: String?,
        transcript: String,
        markers: [MeetingMarker],
        languageCode: String,
        onProgress: @escaping @Sendable (Int, Int) async -> Void
    ) async throws -> MeetingReport {
        let chunks = Self.splitIntoChunks(transcript, maxCharacters: maxChunkCharacters)
        guard !chunks.isEmpty else {
            throw MeetingReportError.emptyTranscript
        }
        if case .unavailable(let reason) = backend.availability(for: languageCode) {
            throw MeetingReportError.modelUnavailable(reason)
        }

        let markersSummary = markers
            .map { "\(DurationFormatter.clock($0.timestamp)) : \($0.label)" }
            .joined(separator: "\n")

        let totalSteps = chunks.count > 1 ? chunks.count + 1 : 1
        var extractions: [ChunkExtractionResult] = []
        var sawSafetyFilter = false

        for (idx, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            await onProgress(idx + 1, totalSteps)
            let recovered = try await extractChunkResilient(
                text: chunk,
                markersContext: markersSummary,
                languageCode: languageCode,
                depth: 0,
                sawSafetyFilter: &sawSafetyFilter
            )
            extractions.append(contentsOf: recovered)
        }

        guard !extractions.isEmpty else {
            throw sawSafetyFilter ? MeetingReportError.safetyFiltered : MeetingReportError.emptyTranscript
        }

        try Task.checkCancellation()
        if chunks.count > 1 {
            await onProgress(totalSteps, totalSteps)
        }
        do {
            return try await backend.synthesizeFinal(
                title: title,
                chunkResults: extractions,
                markersContext: markersSummary,
                languageCode: languageCode
            )
        } catch MeetingReportError.safetyFiltered, MeetingReportError.contextExceeded {
            // Deterministic fallback merge if final synthesis pass itself hits a guardrail/context limit.
            return Self.mergeDeterministically(extractions)
        }
    }

    private func extractChunkResilient(
        text: String,
        markersContext: String,
        languageCode: String,
        depth: Int,
        sawSafetyFilter: inout Bool
    ) async throws -> [ChunkExtractionResult] {
        do {
            let extracted = try await backend.extractChunk(
                text: text,
                markersContext: markersContext,
                languageCode: languageCode
            )
            return [extracted]
        } catch MeetingReportError.contextExceeded {
            guard depth < 2, text.count >= 600 else { return [] }
            let subChunks = Self.splitIntoChunks(text, maxCharacters: max(400, text.count / 2))
            guard subChunks.count > 1 else { return [] }
            var results: [ChunkExtractionResult] = []
            for sub in subChunks {
                try Task.checkCancellation()
                let subResults = try await extractChunkResilient(
                    text: sub,
                    markersContext: markersContext,
                    languageCode: languageCode,
                    depth: depth + 1,
                    sawSafetyFilter: &sawSafetyFilter
                )
                results.append(contentsOf: subResults)
            }
            return results
        } catch MeetingReportError.safetyFiltered {
            sawSafetyFilter = true
            // Subdivide large chunk once so a single flagged sentence does not drop an entire block.
            guard depth < 1, text.count >= 900 else { return [] }
            let subChunks = Self.splitIntoChunks(text, maxCharacters: max(450, text.count / 2))
            guard subChunks.count > 1 else { return [] }
            var results: [ChunkExtractionResult] = []
            for sub in subChunks {
                try Task.checkCancellation()
                let subResults = try await extractChunkResilient(
                    text: sub,
                    markersContext: markersContext,
                    languageCode: languageCode,
                    depth: depth + 1,
                    sawSafetyFilter: &sawSafetyFilter
                )
                results.append(contentsOf: subResults)
            }
            return results
        }
    }

    private static func mergeDeterministically(_ chunks: [ChunkExtractionResult]) -> MeetingReport {
        var seenPoints = Set<String>()
        var points: [String] = []
        var seenDecisions = Set<String>()
        var decisions: [String] = []
        var seenActions = Set<String>()
        var actions: [MeetingAction] = []

        for chunk in chunks {
            for p in chunk.keyPoints where seenPoints.insert(p.lowercased()).inserted {
                points.append(p)
            }
            for d in chunk.decisions where seenDecisions.insert(d.lowercased()).inserted {
                decisions.append(d)
            }
            for a in chunk.actions where seenActions.insert(a.task.lowercased()).inserted {
                actions.append(a)
            }
        }
        let summary = chunks.map(\.summary).filter { !$0.isEmpty }.prefix(3).joined(separator: " ")
        return MeetingReport(
            executiveSummary: summary,
            keyPoints: Array(points.prefix(8)),
            decisions: decisions,
            actions: actions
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
        lines.append("")

        if let report = record.meetingReport {
            lines.append("## \(L10n.tr("report.section.summary"))")
            lines.append("")
            lines.append(report.executiveSummary.isEmpty ? L10n.tr("report.empty.summary") : report.executiveSummary)
            lines.append("")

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
                    lines.append("- [\(check)] \(action.task) (*\(owner)*\(due))")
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
            for seg in segments {
                let clock = DurationFormatter.clock(seg.timestamp)
                if showLangTag, let code = seg.languageCode?.uppercased(), !code.isEmpty {
                    lines.append("**[\(clock) · \(code)]** \(seg.text)")
                } else {
                    lines.append("**[\(clock)]** \(seg.text)")
                }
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
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        do {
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
