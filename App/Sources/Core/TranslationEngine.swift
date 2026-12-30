import Foundation
import Translation

enum TranslationPackStatus: Equatable, Sendable {
    case inactive
    case sameLanguage
    case checking
    case installed
    case needsDownload
    case unsupported
}

protocol TextTranslator: Sendable {
    func availability(from sourceCode: String, to targetCode: String) async -> TranslationPackStatus
    func translate(_ text: String, from sourceCode: String, to targetCode: String) async throws -> String
}

/// On-device Apple Translation engine (iOS 26+ TranslationSession).
/// Works 100% offline (including in background / locked screen) once language packs are installed.
actor AppleOnDeviceTranslator: TextTranslator {
    private var cachedKey: String?
    private var cachedSession: TranslationSession?

    func availability(from sourceCode: String, to targetCode: String) async -> TranslationPackStatus {
        let src = sourceCode.lowercased()
        let dst = targetCode.lowercased()
        if src == dst { return .sameLanguage }

        let availability = LanguageAvailability()
        let status = await availability.status(
            from: Locale.Language(identifier: src),
            to: Locale.Language(identifier: dst)
        )
        switch status {
        case .installed:
            return .installed
        case .supported:
            return .needsDownload
        case .unsupported:
            return .unsupported
        @unknown default:
            return .unsupported
        }
    }

    func invalidateCache() {
        cachedSession?.cancel()
        cachedSession = nil
        cachedKey = nil
    }

    func translate(_ text: String, from sourceCode: String, to targetCode: String) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let src = sourceCode.lowercased()
        let dst = targetCode.lowercased()
        guard src != dst else { return trimmed }

        let key = "\(src)->\(dst)"
        let session: TranslationSession
        if cachedKey == key, let existing = cachedSession {
            session = existing
        } else {
            cachedSession?.cancel()
            let created = TranslationSession(
                installedSource: Locale.Language(identifier: src),
                target: Locale.Language(identifier: dst)
            )
            cachedSession = created
            cachedKey = key
            session = created
        }

        let response = try await session.translate(trimmed)
        return response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Coalescing latest-wins real-time translation coordinator:
/// - Starts translating immediately on the first words (0 ms initial delay, never starved by rapid 160 ms audio chunks).
/// - Never cancels an in-flight translation on identical or continuous chunks; instead coalesces newer text and runs the
///   latest snapshot immediately after each pass finishes, giving smooth continuous real-time improvement.
/// - Runs a final coherent pass after dictation stops or after manual edits.
@MainActor
final class RealtimeTranslationCoordinator {
    private struct Job: Equatable {
        let text: String
        let sourceCode: String
        let targetCode: String
    }

    private let translator: any TextTranslator
    private let cooldownNanoseconds: UInt64
    private var workerTask: Task<Void, Never>?
    private var workerGeneration: UInt64 = 0
    private var latestDesired: Job?
    private var lastCompleted: Job?
    private var urgentRefinementRequested = false
    private var latestResultHandler: (@MainActor (String) -> Void)?
    private var latestBusyHandler: (@MainActor (Bool) -> Void)?

    init(
        translator: any TextTranslator = AppleOnDeviceTranslator(),
        cooldownMilliseconds: UInt64 = 120
    ) {
        self.translator = translator
        self.cooldownNanoseconds = cooldownMilliseconds * 1_000_000
    }

    func reset() {
        workerGeneration &+= 1
        workerTask?.cancel()
        workerTask = nil
        latestDesired = nil
        lastCompleted = nil
        urgentRefinementRequested = false
        latestBusyHandler?(false)
    }

    func checkAvailability(from sourceCode: String, to targetCode: String) async -> TranslationPackStatus {
        await translator.availability(from: sourceCode, to: targetCode)
    }

    /// Requests a live translation update without starving under rapid audio chunks.
    func scheduleLiveTranslation(
        text: String,
        from sourceCode: String,
        to targetCode: String,
        immediate: Bool,
        onBusyChange: (@MainActor (Bool) -> Void)? = nil,
        onResult: @escaping @MainActor (String) -> Void
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let src = sourceCode.lowercased()
        let dst = targetCode.lowercased()

        self.latestResultHandler = onResult
        if let onBusyChange {
            self.latestBusyHandler = onBusyChange
        }

        guard !trimmed.isEmpty, src != dst else {
            workerGeneration &+= 1
            workerTask?.cancel()
            workerTask = nil
            latestDesired = nil
            lastCompleted = nil
            latestBusyHandler?(false)
            onResult("")
            return
        }

        let job = Job(text: trimmed, sourceCode: src, targetCode: dst)
        if job == lastCompleted {
            latestDesired = job
            if workerTask == nil {
                latestBusyHandler?(false)
            }
            return
        }

        latestDesired = job
        if immediate {
            urgentRefinementRequested = true
        }

        // If a worker loop is already running, it will pick up `latestDesired` immediately when the
        // current in-flight pass completes (never cancel and starve it).
        guard workerTask == nil else { return }

        workerGeneration &+= 1
        let gen = workerGeneration
        latestBusyHandler?(true)
        workerTask = Task { [weak self, translator, cooldownNanoseconds] in
            defer {
                if let self, self.workerGeneration == gen {
                    self.workerTask = nil
                    self.latestBusyHandler?(false)
                }
            }

            while !Task.isCancelled {
                guard let self, self.workerGeneration == gen else { break }
                guard let nextJob = self.latestDesired, nextJob != self.lastCompleted else {
                    break
                }
                self.urgentRefinementRequested = false
                self.latestBusyHandler?(true)

                do {
                    let output = try await translator.translate(
                        nextJob.text,
                        from: nextJob.sourceCode,
                        to: nextJob.targetCode
                    )
                    guard !Task.isCancelled, self.workerGeneration == gen else { break }
                    self.lastCompleted = nextJob
                    self.latestResultHandler?(output)
                } catch {
                    guard !Task.isCancelled, self.workerGeneration == gen else { break }
                    // Mark this snapshot attempted so we don't spin on identical failing text,
                    // but continue if a newer snapshot already arrived while this pass was in flight.
                    self.lastCompleted = nextJob
                    if let pending = self.latestDesired, pending != self.lastCompleted {
                        if cooldownNanoseconds > 0 {
                            try? await Task.sleep(nanoseconds: cooldownNanoseconds)
                        }
                        continue
                    }
                    break
                }

                // If more words arrived while translating, take a brief breath (0 ms if refined commit)
                // before translating the latest accumulated text.
                if let pending = self.latestDesired, pending != self.lastCompleted {
                    if !self.urgentRefinementRequested && cooldownNanoseconds > 0 {
                        try? await Task.sleep(nanoseconds: cooldownNanoseconds)
                    }
                } else {
                    break
                }
            }
        }
    }

    /// Final high-coherence translation pass after dictation stops or after user edits transcript.
    func translateFinal(
        text: String,
        from sourceCode: String,
        to targetCode: String
    ) async throws -> String {
        workerGeneration &+= 1
        workerTask?.cancel()
        workerTask = nil
        urgentRefinementRequested = false

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let src = sourceCode.lowercased()
        let dst = targetCode.lowercased()
        guard !trimmed.isEmpty, src != dst else {
            lastCompleted = nil
            latestDesired = nil
            return ""
        }

        let job = Job(text: trimmed, sourceCode: src, targetCode: dst)
        let output = try await translator.translate(trimmed, from: src, to: dst)
        lastCompleted = job
        latestDesired = job
        return output
    }
}
