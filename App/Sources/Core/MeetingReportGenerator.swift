import Foundation
import FoundationModels
import SwiftUI
import UniformTypeIdentifiers

enum MeetingReportError: LocalizedError, Equatable {
    case emptyTranscript
    case modelUnavailable(String)
    case safetyFiltered
    case contextExceeded
    case rateLimited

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
        case .rateLimited:
            return L10n.tr("error.meeting.rate_limited")
        }
    }
}

struct ChunkExtractionResult: Sendable, Equatable {
    let summary: String
    let keyPoints: [String]
    let decisions: [String]
    let actions: [MeetingAction]
}

struct TimedTranscriptChunk: Sendable, Equatable {
    let text: String
    let startTime: Double?
    let endTime: Double?
    let markersContext: String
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
            case .rateLimited, .timeout:
                return MeetingReportError.rateLimited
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
        if (desc.contains("rate") && desc.contains("limit")) || desc.contains("throttl") || desc.contains("timeout") || desc.contains("concurrent") {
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
            let owner = item.owner.trimmingCharacters(in: .whitespacesAndNewlines)
            let due = item.dueDate.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = "\(task.lowercased())|\(owner.lowercased())"
            guard seen.insert(key).inserted else { continue }
            result.append(MeetingAction(
                task: task,
                owner: owner.isEmpty ? nil : owner,
                dueDate: due.isEmpty ? nil : due
            ))
        }
        return result
    }
}

/// Multi-level hierarchical chunked meeting report generator.
/// Handles short 2-minute calls and multi-hour meetings safely inside iOS 26's 4,096-token window
/// via recursive reduction (fan-in <= 6, bounded digest budget), windowed markers, and rate-limit retries.
final class MeetingReportGenerator: Sendable {
    private let backend: any MeetingSummarizerBackend
    private let maxChunkCharacters: Int
    private let maxReductionFanIn: Int
    private let maxReductionDigestCharacters: Int
    private let retryBaseDelayMilliseconds: UInt64

    init(
        backend: (any MeetingSummarizerBackend)? = nil,
        maxChunkCharacters: Int = 2800,
        maxReductionFanIn: Int = 6,
        maxReductionDigestCharacters: Int = 3200,
        retryBaseDelayMilliseconds: UInt64 = 800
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

    /// Builds chunks scoped to their local time window so each extraction call only sees markers
    /// within `[startTime - 30s, endTime + 30s]` instead of flooding every prompt with all meeting markers.
    static func buildTimedChunks(
        segments: [MeetingSegment]?,
        markers: [MeetingMarker],
        fallbackTranscript: String,
        maxCharacters: Int = 2800
    ) -> [TimedTranscriptChunk] {
        let validSegments = (segments ?? [])
            .map { seg -> MeetingSegment in
                MeetingSegment(
                    id: seg.id,
                    timestamp: seg.timestamp,
                    text: seg.text.trimmingCharacters(in: .whitespacesAndNewlines),
                    languageCode: seg.languageCode
                )
            }
            .filter { !$0.text.isEmpty }
            .sorted { $0.timestamp < $1.timestamp }

        guard !validSegments.isEmpty else {
            let allMarkers = formatMarkers(markers)
            return splitIntoChunks(fallbackTranscript, maxCharacters: maxCharacters).map {
                TimedTranscriptChunk(text: $0, startTime: nil, endTime: nil, markersContext: allMarkers)
            }
        }

        // Flatten overly long individual segments while preserving their timestamps.
        var expanded: [(timestamp: Double, text: String)] = []
        for seg in validSegments {
            if seg.text.count <= maxCharacters {
                expanded.append((seg.timestamp, seg.text))
            } else {
                for piece in splitIntoChunks(seg.text, maxCharacters: maxCharacters) {
                    expanded.append((seg.timestamp, piece))
                }
            }
        }

        struct RawBucket {
            var text: String
            let startTime: Double
            var lastSegmentTime: Double
        }

        var buckets: [RawBucket] = []
        for item in expanded {
            if var current = buckets.last, current.text.count + 2 + item.text.count <= maxCharacters {
                current.text += "\n\n" + item.text
                current.lastSegmentTime = max(current.lastSegmentTime, item.timestamp)
                buckets[buckets.count - 1] = current
            } else {
                buckets.append(RawBucket(text: item.text, startTime: item.timestamp, lastSegmentTime: item.timestamp))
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
                markersContext: formatMarkers(scoped)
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
        languageCode: String,
        onProgress: @escaping @Sendable (Int, Int) async -> Void
    ) async throws -> MeetingReportGenerationResult {
        let timedChunks = Self.buildTimedChunks(
            segments: segments,
            markers: markers,
            fallbackTranscript: transcript,
            maxCharacters: maxChunkCharacters
        )
        guard !timedChunks.isEmpty else {
            throw MeetingReportError.emptyTranscript
        }
        if case .unavailable(let reason) = backend.availability(for: languageCode) {
            throw MeetingReportError.modelUnavailable(reason)
        }

        let compactMarkersSummary = Self.formatMarkers(markers, maxCharacters: 450)
        let extraReductionSteps = Self.estimatedReductionSteps(
            chunkCount: timedChunks.count,
            fanIn: maxReductionFanIn
        )
        let totalSteps = timedChunks.count > 1 ? timedChunks.count + extraReductionSteps + 1 : 1
        var currentStep = 0

        var extractions: [ChunkExtractionResult] = []
        var sawSafetyFilter = false
        var leafProcessed = 0
        var leafSkipped = 0

        for chunk in timedChunks {
            try Task.checkCancellation()
            currentStep += 1
            await onProgress(min(currentStep, totalSteps), totalSteps)
            let outcome = try await extractChunkResilient(
                text: chunk.text,
                markersContext: chunk.markersContext,
                languageCode: languageCode,
                depth: 0,
                sawSafetyFilter: &sawSafetyFilter
            )
            extractions.append(contentsOf: outcome.results)
            leafProcessed += outcome.processedCount
            leafSkipped += outcome.skippedCount
        }

        guard !extractions.isEmpty else {
            throw sawSafetyFilter ? MeetingReportError.safetyFiltered : MeetingReportError.emptyTranscript
        }

        let coverage = MeetingReportCoverage(
            processedBlocks: leafProcessed,
            totalBlocks: max(1, leafProcessed + leafSkipped),
            skippedBlocks: leafSkipped
        )

        try Task.checkCancellation()

        // Multi-level recursive reduction when extracted blocks exceed fan-in or token/char budget.
        let reduced = try await reduceChunkResultsHierarchically(
            title: title,
            chunkResults: extractions,
            languageCode: languageCode,
            currentStep: &currentStep,
            totalSteps: totalSteps,
            onProgress: onProgress
        )

        if timedChunks.count > 1 {
            await onProgress(totalSteps, totalSteps)
        }

        let finalReport: MeetingReport
        do {
            finalReport = try await withRateLimitRetry {
                try await self.backend.synthesizeFinal(
                    title: title,
                    chunkResults: reduced,
                    markersContext: compactMarkersSummary,
                    languageCode: languageCode
                )
            }
        } catch MeetingReportError.safetyFiltered, MeetingReportError.contextExceeded {
            finalReport = Self.mergeDeterministically(reduced)
        }

        return MeetingReportGenerationResult(report: finalReport, coverage: coverage)
    }

    private func reduceChunkResultsHierarchically(
        title: String?,
        chunkResults: [ChunkExtractionResult],
        languageCode: String,
        currentStep: inout Int,
        totalSteps: Int,
        onProgress: @escaping @Sendable (Int, Int) async -> Void
    ) async throws -> [ChunkExtractionResult] {
        var current = chunkResults
        var round = 0

        while (current.count > maxReductionFanIn || Self.estimatedDigestCharacters(for: current) > maxReductionDigestCharacters)
            && current.count > 1
            && round < 6 {
            round += 1
            let batches = Self.partitionForReduction(
                current,
                maxFanIn: maxReductionFanIn,
                maxDigestChars: maxReductionDigestCharacters
            )
            // Guard against non-shrinking single-item batches
            guard batches.count < current.count else { break }

            var nextLevel: [ChunkExtractionResult] = []
            for batch in batches {
                try Task.checkCancellation()
                currentStep = min(currentStep + 1, max(1, totalSteps - 1))
                await onProgress(currentStep, totalSteps)

                if batch.count == 1, let only = batch.first {
                    nextLevel.append(only)
                    continue
                }
                let batchReport: MeetingReport
                do {
                    batchReport = try await withRateLimitRetry {
                        try await self.backend.synthesizeFinal(
                            title: title,
                            chunkResults: batch,
                            markersContext: "",
                            languageCode: languageCode
                        )
                    }
                } catch MeetingReportError.safetyFiltered, MeetingReportError.contextExceeded {
                    batchReport = Self.mergeDeterministically(batch)
                }
                nextLevel.append(ChunkExtractionResult(
                    summary: batchReport.executiveSummary,
                    keyPoints: Array(batchReport.keyPoints.prefix(6)),
                    decisions: batchReport.decisions,
                    actions: batchReport.actions
                ))
            }
            current = nextLevel
        }

        return current
    }

    static func partitionForReduction(
        _ items: [ChunkExtractionResult],
        maxFanIn: Int,
        maxDigestChars: Int
    ) -> [[ChunkExtractionResult]] {
        var batches: [[ChunkExtractionResult]] = []
        var currentBatch: [ChunkExtractionResult] = []
        var currentChars = 0

        for item in items {
            let itemChars = estimatedDigestCharacters(for: item)
            let wouldExceedCount = currentBatch.count >= maxFanIn
            let wouldExceedChars = !currentBatch.isEmpty && (currentChars + itemChars > maxDigestChars)
            if wouldExceedCount || (wouldExceedChars && currentBatch.count >= 2) {
                batches.append(currentBatch)
                currentBatch = [item]
                currentChars = itemChars
            } else {
                currentBatch.append(item)
                currentChars += itemChars
            }
        }
        if !currentBatch.isEmpty {
            batches.append(currentBatch)
        }
        return batches
    }

    static func estimatedDigestCharacters(for chunk: ChunkExtractionResult) -> Int {
        var count = 48 + chunk.summary.count
        for p in chunk.keyPoints { count += p.count + 3 }
        for d in chunk.decisions { count += d.count + 3 }
        for a in chunk.actions {
            count += a.task.count + (a.owner?.count ?? 0) + (a.dueDate?.count ?? 0) + 10
        }
        return count
    }

    static func estimatedDigestCharacters(for chunks: [ChunkExtractionResult]) -> Int {
        chunks.reduce(0) { $0 + estimatedDigestCharacters(for: $1) }
    }

    private static func estimatedReductionSteps(chunkCount: Int, fanIn: Int) -> Int {
        guard chunkCount > fanIn else { return 0 }
        var steps = 0
        var remaining = chunkCount
        var guardRounds = 0
        while remaining > fanIn && guardRounds < 6 {
            let groups = Int(ceil(Double(remaining) / Double(fanIn)))
            steps += groups
            remaining = groups
            guardRounds += 1
        }
        return steps
    }

    private func withRateLimitRetry<T: Sendable>(
        maxRetries: Int = 2,
        _ operation: () async throws -> T
    ) async throws -> T {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch MeetingReportError.rateLimited {
                guard attempt < maxRetries else {
                    throw MeetingReportError.rateLimited
                }
                let delayMs = retryBaseDelayMilliseconds * UInt64(1 << attempt)
                attempt += 1
                if delayMs > 0 {
                    try await Task.sleep(for: .milliseconds(delayMs))
                }
            }
        }
    }

    private func extractChunkResilient(
        text: String,
        markersContext: String,
        languageCode: String,
        depth: Int,
        sawSafetyFilter: inout Bool
    ) async throws -> (results: [ChunkExtractionResult], processedCount: Int, skippedCount: Int) {
        do {
            let extracted = try await withRateLimitRetry {
                try await self.backend.extractChunk(
                    text: text,
                    markersContext: markersContext,
                    languageCode: languageCode
                )
            }
            return ([extracted], 1, 0)
        } catch MeetingReportError.contextExceeded {
            guard depth < 2, text.count >= 600 else { return ([], 0, 1) }
            let subChunks = Self.splitIntoChunks(text, maxCharacters: max(400, text.count / 2))
            guard subChunks.count > 1 else { return ([], 0, 1) }
            var results: [ChunkExtractionResult] = []
            var processed = 0
            var skipped = 0
            for sub in subChunks {
                try Task.checkCancellation()
                let subOut = try await extractChunkResilient(
                    text: sub,
                    markersContext: markersContext,
                    languageCode: languageCode,
                    depth: depth + 1,
                    sawSafetyFilter: &sawSafetyFilter
                )
                results.append(contentsOf: subOut.results)
                processed += subOut.processedCount
                skipped += subOut.skippedCount
            }
            return (results, processed, skipped)
        } catch MeetingReportError.safetyFiltered {
            sawSafetyFilter = true
            guard depth < 1, text.count >= 900 else { return ([], 0, 1) }
            let subChunks = Self.splitIntoChunks(text, maxCharacters: max(450, text.count / 2))
            guard subChunks.count > 1 else { return ([], 0, 1) }
            var results: [ChunkExtractionResult] = []
            var processed = 0
            var skipped = 0
            for sub in subChunks {
                try Task.checkCancellation()
                let subOut = try await extractChunkResilient(
                    text: sub,
                    markersContext: markersContext,
                    languageCode: languageCode,
                    depth: depth + 1,
                    sawSafetyFilter: &sawSafetyFilter
                )
                results.append(contentsOf: subOut.results)
                processed += subOut.processedCount
                skipped += subOut.skippedCount
            }
            return (results, processed, skipped)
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
            for a in chunk.actions {
                let key = "\(a.task.lowercased())|\((a.owner ?? "").lowercased())"
                if seenActions.insert(key).inserted {
                    actions.append(a)
                }
            }
        }

        let nonEmptySummaries = chunks.map(\.summary).filter { !$0.isEmpty }
        let selectedSummaries: [String]
        if nonEmptySummaries.count <= 3 {
            selectedSummaries = nonEmptySummaries
        } else {
            // Preserve beginning, middle, and closing conclusions instead of truncating to the opening.
            let midIndex = nonEmptySummaries.count / 2
            selectedSummaries = [
                nonEmptySummaries[0],
                nonEmptySummaries[midIndex],
                nonEmptySummaries[nonEmptySummaries.count - 1]
            ]
        }

        return MeetingReport(
            executiveSummary: selectedSummaries.joined(separator: " "),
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
