import BackgroundTasks
import CryptoKit
import Foundation
import os
import UIKit

/// Lightweight metadata describing an interrupted report generation saved on disk,
/// used by the UI to show exact resumable progress without exposing full chunk payloads.
struct MeetingReportCheckpointSummary: Equatable, Sendable {
    let completedChunks: Int
    let totalChunks: Int
    let updatedAt: Date

    var fraction: Double {
        guard totalChunks > 0 else { return 0 }
        return min(1.0, max(0.0, Double(completedChunks) / Double(totalChunks)))
    }
}

/// Durable per-meeting report generation checkpoint written atomically after every extracted block
/// and participant synthesis so multi-hour meetings never lose progress on background suspension,
/// thermal throttling, rate limits, cancellation, or app restart.
struct MeetingReportCheckpoint: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let recordID: UUID
    let sourceRevision: Int
    let languageCode: String
    let template: MeetingReportTemplate
    let chunkSignature: String
    let totalChunks: Int
    var nextChunkIndex: Int
    var extractions: [ChunkExtractionResult]
    var allFacts: [MeetingFact]
    var participantSummaries: [ParticipantSummary]
    var leafProcessed: Int
    var leafSkipped: Int
    var sawSafetyFilter: Bool
    var deterministicFallbacks: Int
    var previousSummaryHint: String?
    var updatedAt: Date

    static let currentSchemaVersion = 2

    var summary: MeetingReportCheckpointSummary {
        MeetingReportCheckpointSummary(
            completedChunks: min(nextChunkIndex, totalChunks),
            totalChunks: totalChunks,
            updatedAt: updatedAt
        )
    }

    func isStructurallyValid(
        expectedRecordID: UUID,
        expectedRevision: Int,
        expectedSignature: String? = nil,
        expectedTotalChunks: Int? = nil
    ) -> Bool {
        guard schemaVersion == Self.currentSchemaVersion,
              recordID == expectedRecordID,
              sourceRevision == expectedRevision,
              totalChunks > 0,
              nextChunkIndex >= 0,
              nextChunkIndex <= totalChunks,
              leafProcessed >= 0,
              leafSkipped >= 0,
              deterministicFallbacks >= 0 else {
            return false
        }
        if let expectedSignature, chunkSignature != expectedSignature {
            return false
        }
        if let expectedTotalChunks, totalChunks != expectedTotalChunks {
            return false
        }
        // Every processed chunk yields at least one processed or skipped leaf; recursive halving can split up to 8x.
        if nextChunkIndex > 0 {
            guard (leafProcessed + leafSkipped) >= nextChunkIndex else { return false }
        } else {
            guard leafProcessed == 0, leafSkipped == 0, extractions.isEmpty else { return false }
        }
        let maxExpectedExtractions = max(8, nextChunkIndex * 16)
        guard extractions.count <= maxExpectedExtractions else { return false }
        // Participant summaries are only built after all chunks are extracted, and names must be unique.
        if !participantSummaries.isEmpty {
            guard nextChunkIndex == totalChunks, participantSummaries.count <= 12 else { return false }
            var seenNames = Set<String>()
            for item in participantSummaries {
                let key = item.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr"))
                guard !key.isEmpty, seenNames.insert(key).inserted else { return false }
            }
        }
        return true
    }
}

/// Thread-safe, per-record serialized, atomic disk store for resumable meeting report checkpoints.
/// Guards all background writes/deletes with an active `runToken` so a cancelled or stale run can
/// never resurrect a deleted checkpoint or overwrite a newer run's checkpoint.
/// Uses `.completeFileProtectionUntilFirstUserAuthentication` so background tasks can still
/// persist progress while the iPhone screen is locked.
final class MeetingReportCheckpointStore: @unchecked Sendable {
    private let directory: URL
    private let ioQueue = DispatchQueue(label: "ca.gth.vokel.reportCheckpointStore", qos: .utility)
    private var activeRunTokens: [UUID: UUID] = [:]

    init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.directory = support
                .appendingPathComponent("Vokel", isDirectory: true)
                .appendingPathComponent("ReportCheckpoints", isDirectory: true)
        }
    }

    private func fileURL(for recordID: UUID) -> URL {
        directory.appendingPathComponent("\(recordID.uuidString).json")
    }

    /// Registers a new active generation run for `recordID` and returns its ownership token.
    func claimRun(for recordID: UUID) -> UUID {
        let token = UUID()
        ioQueue.sync {
            activeRunTokens[recordID] = token
        }
        return token
    }

    /// Invalidates any active run token for `recordID` and deletes the on-disk checkpoint immediately.
    @discardableResult
    func invalidateAndDelete(recordID: UUID) -> Bool {
        ioQueue.sync {
            activeRunTokens.removeValue(forKey: recordID)
            return deleteFileLocked(recordID: recordID)
        }
    }

    @discardableResult
    func save(_ checkpoint: MeetingReportCheckpoint, runToken: UUID? = nil) -> Bool {
        ioQueue.sync {
            if let runToken, activeRunTokens[checkpoint.recordID] != runToken {
                return false
            }
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(checkpoint)
                let target = fileURL(for: checkpoint.recordID)
                try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                return true
            } catch {
                return false
            }
        }
    }

    func load(
        recordID: UUID,
        expectedRevision: Int,
        expectedSignature: String,
        expectedTotalChunks: Int,
        runToken: UUID? = nil
    ) -> MeetingReportCheckpoint? {
        ioQueue.sync {
            if let runToken, activeRunTokens[recordID] != runToken {
                return nil
            }
            guard let cp = loadRawLocked(recordID: recordID) else { return nil }
            guard cp.isStructurallyValid(
                expectedRecordID: recordID,
                expectedRevision: expectedRevision,
                expectedSignature: expectedSignature,
                expectedTotalChunks: expectedTotalChunks
            ) else {
                _ = deleteFileLocked(recordID: recordID)
                return nil
            }
            return cp
        }
    }

    func peekSummary(
        recordID: UUID,
        expectedRevision: Int,
        expectedSignature: String? = nil,
        expectedTotalChunks: Int? = nil
    ) -> MeetingReportCheckpointSummary? {
        ioQueue.sync {
            guard let cp = loadRawLocked(recordID: recordID),
                  cp.nextChunkIndex > 0,
                  cp.isStructurallyValid(
                    expectedRecordID: recordID,
                    expectedRevision: expectedRevision,
                    expectedSignature: expectedSignature,
                    expectedTotalChunks: expectedTotalChunks
                  ) else {
                return nil
            }
            return cp.summary
        }
    }

    @discardableResult
    func delete(recordID: UUID, runToken: UUID? = nil) -> Bool {
        ioQueue.sync {
            if let runToken {
                guard activeRunTokens[recordID] == runToken else { return false }
                activeRunTokens.removeValue(forKey: recordID)
            } else {
                activeRunTokens.removeValue(forKey: recordID)
            }
            return deleteFileLocked(recordID: recordID)
        }
    }

    func purgeOrphans(keeping validRecordIDs: Set<UUID>) {
        ioQueue.sync {
            let fm = FileManager.default
            guard let items = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
            for item in items where item.pathExtension.lowercased() == "json" {
                let stem = item.deletingPathExtension().lastPathComponent
                if let uuid = UUID(uuidString: stem), validRecordIDs.contains(uuid) {
                    continue
                }
                if let uuid = UUID(uuidString: stem) {
                    activeRunTokens.removeValue(forKey: uuid)
                }
                try? fm.removeItem(at: item)
            }
        }
    }

    private func deleteFileLocked(recordID: UUID) -> Bool {
        let url = fileURL(for: recordID)
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return true }
        do {
            try fm.removeItem(at: url)
            return true
        } catch {
            return false
        }
    }

    private func loadRawLocked(recordID: UUID) -> MeetingReportCheckpoint? {
        let url = fileURL(for: recordID)
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        if let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
           vals.isRegularFile != true || vals.isSymbolicLink == true {
            return nil
        }
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(MeetingReportCheckpoint.self, from: data)
    }

    /// Computes a canonical, length-prefixed SHA-256 signature covering every effective input
    /// (chunk text, start/end times, markers, speaker labels, unlabeled flag, template, language,
    /// participants, and extraction config version) so checkpoints never resume across mismatched inputs.
    static func chunkSignature(
        chunks: [TimedTranscriptChunk],
        template: MeetingReportTemplate,
        languageCode: String,
        participants: [String],
        configVersion: String = "v2"
    ) -> String {
        var hasher = SHA256()
        func feed(_ str: String) {
            let bytes = Data(str.utf8)
            var len = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &len) { hasher.update(bufferPointer: $0) }
            hasher.update(data: bytes)
        }

        feed(configVersion)
        feed(template.rawValue)
        feed(languageCode.lowercased())
        feed("\(chunks.count)")
        feed("\(participants.count)")
        for person in participants {
            feed(person)
        }
        for chunk in chunks {
            feed(chunk.text)
            let startMs = chunk.startTime.map { Int64(($0 * 1000).rounded()) } ?? -1
            let endMs = chunk.endTime.map { Int64(($0 * 1000).rounded()) } ?? -1
            feed("\(startMs):\(endMs):\(chunk.hasUnlabeledSpeech ? 1 : 0)")
            feed(chunk.markersContext)
            feed("\(chunk.speakerLabels.count)")
            for label in chunk.speakerLabels {
                feed(label)
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Progress handle forwarded to long-running meeting jobs so iOS 26 `BGContinuedProcessingTask`
/// updates its Lock Screen / Dynamic Island progress indicator and stays alive cleanly.
final class ContinuedWorkProgressHandle: Sendable {
    private let onUpdate: @Sendable (_ completed: Int64, _ total: Int64, _ subtitle: String) -> Void
    private let isExpiredCheck: @Sendable () -> Bool

    init(
        onUpdate: @escaping @Sendable (_ completed: Int64, _ total: Int64, _ subtitle: String) -> Void,
        isExpiredCheck: @escaping @Sendable () -> Bool
    ) {
        self.onUpdate = onUpdate
        self.isExpiredCheck = isExpiredCheck
    }

    var wasExpiredBySystem: Bool { isExpiredCheck() }

    func report(completed: Int, total: Int, subtitle: String) {
        onUpdate(Int64(max(0, completed)), Int64(max(1, total)), subtitle)
    }
}

/// Reference-counted screen-awake helper preventing iOS auto-lock from interrupting foreground
/// multi-minute AI/audio jobs while restoring the exact prior `isIdleTimerDisabled` setting on release.
@MainActor
final class ForegroundIdleTimerKeeper {
    static let shared = ForegroundIdleTimerKeeper()
    private var activeTokens = Set<UUID>()
    private var initialIdleTimerDisabled: Bool?

    func acquire() -> UUID {
        let token = UUID()
        if activeTokens.isEmpty {
            initialIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
        }
        activeTokens.insert(token)
        UIApplication.shared.isIdleTimerDisabled = true
        return token
    }

    func release(_ token: UUID) {
        activeTokens.remove(token)
        if activeTokens.isEmpty {
            let restore = initialIdleTimerDisabled ?? false
            initialIdleTimerDisabled = nil
            UIApplication.shared.isIdleTimerDisabled = restore
        }
    }
}

/// Executes user-initiated multi-minute on-device jobs (long meeting reports, refined re-ASR,
/// neural diarization) using iOS 26's native `BGContinuedProcessingTask` when available, with
/// live Lock Screen progress, zero closure retention leaks, and clean foreground fallback.
enum MeetingContinuedTaskRunner {
    static let wildcardIdentifierPrefix = "ca.gth.vokel.meeting-work"

    struct Outcome<T: Sendable>: Sendable {
        let value: T?
        let error: Error?
        let wasCancelled: Bool
        let wasExpiredBySystem: Bool
    }

    private final class OperationBox<T: Sendable>: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<(@Sendable (ContinuedWorkProgressHandle) async throws -> T)?>(initialState: nil)

        init(_ op: @escaping @Sendable (ContinuedWorkProgressHandle) async throws -> T) {
            lock.withLock { $0 = op }
        }

        func take() -> (@Sendable (ContinuedWorkProgressHandle) async throws -> T)? {
            lock.withLock { op in
                let taken = op
                op = nil
                return taken
            }
        }

        func clear() {
            lock.withLock { $0 = nil }
        }
    }

    private final class RunnerState<T: Sendable>: Sendable {
        struct State: Sendable {
            var claimed = false
            var submitted = false
            var cancelledByCaller = false
            var expiredBySystem = false
            var finished = false
            var bgTaskCompleted = false
            var workTask: Task<Void, Never>?
            var finishHandler: (@Sendable (Outcome<T>) -> Void)?
        }

        let lock = OSAllocatedUnfairLock(initialState: State())

        /// Installs the finish handler atomically. If the runner already terminated (for example,
        /// caller cancelled before entering the continuation), returns the terminal outcome immediately.
        func installFinishHandler(_ handler: @escaping @Sendable (Outcome<T>) -> Void) -> Outcome<T>? {
            lock.withLock { s in
                if s.finished || s.cancelledByCaller {
                    s.finished = true
                    s.finishHandler = nil
                    return Outcome(value: nil, error: nil, wasCancelled: true, wasExpiredBySystem: false)
                }
                if s.expiredBySystem {
                    s.finished = true
                    s.finishHandler = nil
                    return Outcome(value: nil, error: nil, wasCancelled: false, wasExpiredBySystem: true)
                }
                s.finishHandler = handler
                return nil
            }
        }

        func canSubmit() -> Bool {
            lock.withLock { !$0.claimed && !$0.cancelledByCaller && !$0.finished }
        }

        /// Marks the BGTask request submitted; returns `true` if caller already cancelled mid-submit.
        func markSubmittedAndCheckCancelled() -> Bool {
            lock.withLock { s in
                s.submitted = true
                return s.cancelledByCaller || s.finished
            }
        }

        func tryClaim() -> Bool {
            lock.withLock { s in
                if s.claimed || s.cancelledByCaller || s.finished { return false }
                s.claimed = true
                return true
            }
        }

        func setWorkTask(_ task: Task<Void, Never>) {
            let shouldCancel = lock.withLock { s -> Bool in
                if s.finished || s.cancelledByCaller || s.expiredBySystem {
                    return true
                }
                s.workTask = task
                return false
            }
            if shouldCancel {
                task.cancel()
            }
        }

        var isTerminal: Bool {
            lock.withLock { $0.finished || $0.cancelledByCaller || $0.expiredBySystem }
        }

        var isExpired: Bool {
            lock.withLock { $0.expiredBySystem }
        }

        var wasCancelledByCaller: Bool {
            lock.withLock { $0.cancelledByCaller }
        }

        /// Single terminal transition for caller cancellation; takes precedence over system expiration.
        func cancelFromOuterTask() -> (workTask: Task<Void, Never>?, needsSchedulerCancel: Bool, finish: (@Sendable (Outcome<T>) -> Void)?) {
            lock.withLock { s in
                s.cancelledByCaller = true
                let running = s.workTask
                let needsCancel = s.submitted
                if !s.finished {
                    s.finished = true
                    s.workTask = nil
                    let handler = s.finishHandler
                    s.finishHandler = nil
                    return (running, needsCancel, handler)
                }
                return (running, needsCancel, nil)
            }
        }

        /// Single terminal transition for system expiration (BGTask or UIBackgroundTask expirationHandler).
        func expireFromSystem() -> (workTask: Task<Void, Never>?, finish: (@Sendable (Outcome<T>) -> Void)?, outcome: Outcome<T>?) {
            lock.withLock { s in
                if s.cancelledByCaller {
                    let running = s.workTask
                    s.workTask = nil
                    return (running, nil, nil)
                }
                s.expiredBySystem = true
                let running = s.workTask
                if !s.finished {
                    s.finished = true
                    s.workTask = nil
                    let handler = s.finishHandler
                    s.finishHandler = nil
                    return (running, handler, Outcome(value: nil, error: nil, wasCancelled: false, wasExpiredBySystem: true))
                }
                return (running, nil, nil)
            }
        }

        /// Single terminal transition when `operation` finishes normally or throws.
        func completeFromOperation(_ outcome: Outcome<T>) -> (@Sendable (Outcome<T>) -> Void)? {
            lock.withLock { s in
                s.workTask = nil
                if s.finished { return nil }
                s.finished = true
                let handler = s.finishHandler
                s.finishHandler = nil
                return handler
            }
        }

        func finishBGTask(_ bgTask: BGContinuedProcessingTask, success: Bool) {
            let shouldFinish = lock.withLock { s -> Bool in
                if s.bgTaskCompleted { return false }
                s.bgTaskCompleted = true
                return true
            }
            if shouldFinish {
                bgTask.expirationHandler = nil
                bgTask.setTaskCompleted(success: success)
            }
        }
    }

    @MainActor
    private final class ForegroundBGTaskBox {
        var id: UIBackgroundTaskIdentifier = .invalid
        func end() {
            if id != .invalid {
                let current = id
                id = .invalid
                UIApplication.shared.endBackgroundTask(current)
            }
        }
    }

    /// Runs `operation` inside a freshly registered `BGContinuedProcessingTask` (or falls back
    /// transparently to foreground `beginBackgroundTask` on Simulator / queue refusal).
    /// Always keeps the foreground screen awake while active and enforces a single terminal outcome.
    static func run<T: Sendable>(
        title: String,
        initialSubtitle: String,
        operation: @escaping @Sendable (ContinuedWorkProgressHandle) async throws -> T
    ) async -> Outcome<T> {
        let idleToken = await MainActor.run { ForegroundIdleTimerKeeper.shared.acquire() }
        defer {
            Task { @MainActor in
                ForegroundIdleTimerKeeper.shared.release(idleToken)
            }
        }

        let uniqueID = "\(wildcardIdentifierPrefix).\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))"
        let state = RunnerState<T>()
        let opBox = OperationBox(operation)
        let scheduler = BGTaskScheduler.shared

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Outcome<T>, Never>) in
                let continuationResumed = OSAllocatedUnfairLock(initialState: false)
                @Sendable func finishOnce(_ outcome: Outcome<T>) {
                    let canResume = continuationResumed.withLock { flag -> Bool in
                        if flag { return false }
                        flag = true
                        return true
                    }
                    if canResume {
                        opBox.clear()
                        continuation.resume(returning: outcome)
                    }
                }
                if let alreadyTerminal = state.installFinishHandler(finishOnce) {
                    finishOnce(alreadyTerminal)
                    return
                }

                if Task.isCancelled {
                    _ = state.cancelFromOuterTask()
                    finishOnce(Outcome(value: nil, error: nil, wasCancelled: true, wasExpiredBySystem: false))
                    return
                }

                let registered = scheduler.register(forTaskWithIdentifier: uniqueID, using: nil) { rawTask in
                    guard let continuedTask = rawTask as? BGContinuedProcessingTask else {
                        rawTask.setTaskCompleted(success: false)
                        return
                    }
                    guard state.tryClaim(), let op = opBox.take() else {
                        continuedTask.setTaskCompleted(success: false)
                        return
                    }

                    continuedTask.progress.totalUnitCount = 100
                    continuedTask.progress.completedUnitCount = 0
                    continuedTask.expirationHandler = {
                        let (running, finish, outcome) = state.expireFromSystem()
                        running?.cancel()
                        state.finishBGTask(continuedTask, success: false)
                        if let outcome {
                            finish?(outcome)
                        }
                    }

                    let handle = ContinuedWorkProgressHandle(
                        onUpdate: { completed, total, subtitle in
                            guard !state.isTerminal else { return }
                            let safeTotal = max(1, total)
                            continuedTask.progress.totalUnitCount = safeTotal
                            continuedTask.progress.completedUnitCount = min(max(0, completed), safeTotal)
                            continuedTask.updateTitle(title, subtitle: subtitle)
                        },
                        isExpiredCheck: { state.isExpired }
                    )

                    let inner = Task {
                        guard !state.isTerminal, !Task.isCancelled else {
                            state.finishBGTask(continuedTask, success: false)
                            return
                        }
                        let outcome: Outcome<T>
                        let succeeded: Bool
                        do {
                            let val = try await op(handle)
                            if state.wasCancelledByCaller {
                                outcome = Outcome(value: nil, error: nil, wasCancelled: true, wasExpiredBySystem: false)
                                succeeded = false
                            } else if state.isExpired {
                                outcome = Outcome(value: nil, error: nil, wasCancelled: false, wasExpiredBySystem: true)
                                succeeded = false
                            } else {
                                outcome = Outcome(value: val, error: nil, wasCancelled: false, wasExpiredBySystem: false)
                                succeeded = true
                            }
                        } catch is CancellationError {
                            let callerCancel = state.wasCancelledByCaller
                            let expired = !callerCancel && state.isExpired
                            outcome = Outcome(value: nil, error: nil, wasCancelled: !expired, wasExpiredBySystem: expired)
                            succeeded = false
                        } catch {
                            let callerCancel = state.wasCancelledByCaller
                            let expired = !callerCancel && state.isExpired
                            outcome = Outcome(
                                value: nil,
                                error: (callerCancel || expired) ? nil : error,
                                wasCancelled: callerCancel,
                                wasExpiredBySystem: expired
                            )
                            succeeded = false
                        }
                        state.finishBGTask(continuedTask, success: succeeded)
                        if let finish = state.completeFromOperation(outcome) {
                            finish(outcome)
                        }
                    }
                    state.setWorkTask(inner)
                }

                @Sendable func runForegroundFallback() {
                    guard state.tryClaim(), let op = opBox.take() else { return }
                    scheduler.cancel(taskRequestWithIdentifier: uniqueID)

                    let inner = Task {
                        guard !state.isTerminal, !Task.isCancelled else { return }
                        let bgBox: ForegroundBGTaskBox = await MainActor.run {
                            let box = ForegroundBGTaskBox()
                            box.id = UIApplication.shared.beginBackgroundTask(withName: uniqueID) {
                                let (running, finish, outcome) = state.expireFromSystem()
                                running?.cancel()
                                box.end()
                                if let outcome {
                                    finish?(outcome)
                                }
                            }
                            return box
                        }
                        defer {
                            Task { @MainActor in
                                bgBox.end()
                            }
                        }
                        guard !state.isTerminal, !Task.isCancelled else { return }

                        let handle = ContinuedWorkProgressHandle(
                            onUpdate: { _, _, _ in },
                            isExpiredCheck: { state.isExpired }
                        )
                        let outcome: Outcome<T>
                        do {
                            let val = try await op(handle)
                            if state.wasCancelledByCaller {
                                outcome = Outcome(value: nil, error: nil, wasCancelled: true, wasExpiredBySystem: false)
                            } else if state.isExpired {
                                outcome = Outcome(value: nil, error: nil, wasCancelled: false, wasExpiredBySystem: true)
                            } else {
                                outcome = Outcome(value: val, error: nil, wasCancelled: false, wasExpiredBySystem: false)
                            }
                        } catch is CancellationError {
                            let callerCancel = state.wasCancelledByCaller
                            let expired = !callerCancel && state.isExpired
                            outcome = Outcome(value: nil, error: nil, wasCancelled: !expired, wasExpiredBySystem: expired)
                        } catch {
                            let callerCancel = state.wasCancelledByCaller
                            let expired = !callerCancel && state.isExpired
                            outcome = Outcome(
                                value: nil,
                                error: (callerCancel || expired) ? nil : error,
                                wasCancelled: callerCancel,
                                wasExpiredBySystem: expired
                            )
                        }
                        if let finish = state.completeFromOperation(outcome) {
                            finish(outcome)
                        }
                    }
                    state.setWorkTask(inner)
                }

                guard registered else {
                    runForegroundFallback()
                    return
                }

                guard state.canSubmit() else { return }

                let request = BGContinuedProcessingTaskRequest(
                    identifier: uniqueID,
                    title: title,
                    subtitle: initialSubtitle
                )
                request.strategy = .fail
                request.requiredResources = []

                do {
                    try scheduler.submit(request)
                } catch {
                    runForegroundFallback()
                    return
                }

                if state.markSubmittedAndCheckCancelled() {
                    scheduler.cancel(taskRequestWithIdentifier: uniqueID)
                    return
                }

                // Safety net strictly if an accepted request fails to invoke launchHandler promptly
                // (e.g., iOS Simulator or edge-case daemon stall). Generous on hardware so real iOS 26
                // continued tasks always claim cleanly first.
                Task {
                    #if targetEnvironment(simulator)
                    let waitMs = 150
                    #else
                    let waitMs = 4500
                    #endif
                    try? await Task.sleep(for: .milliseconds(waitMs))
                    runForegroundFallback()
                }
            }
        } onCancel: {
            let (running, needsCancel, finish) = state.cancelFromOuterTask()
            running?.cancel()
            if needsCancel {
                scheduler.cancel(taskRequestWithIdentifier: uniqueID)
            }
            opBox.clear()
            finish?(Outcome(value: nil, error: nil, wasCancelled: true, wasExpiredBySystem: false))
        }
    }
}
