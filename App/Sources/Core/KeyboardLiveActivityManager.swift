import ActivityKit
import Foundation

/// Manages the local Dynamic Island / Lock Screen Live Activity for `VokelKeyboard` standby.
/// Uses a monotonic `generation` counter so a late `startOrUpdate` can never resurrect an activity
/// after `endAll()` has been called during disarming, and strictly reuses only `.active`/`.stale` activities
/// matching the current `sessionID`.
@MainActor
final class KeyboardLiveActivityManager {
    static let shared = KeyboardLiveActivityManager()

    private var currentActivity: Activity<VokelKeyboardActivityAttributes>?
    private var generation: UInt64 = 0
    private var updateTask: Task<Void, Never>?

    private init() {}

    /// Schedules a coalesced Live Activity update, cancelling any superseded update task.
    func scheduleUpdate(
        sessionID: String,
        isRecording: Bool,
        armedUntil: Date,
        languageCode: String,
        translationTargetCode: String
    ) {
        generation &+= 1
        let expectedGen = generation
        updateTask?.cancel()
        updateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.performStartOrUpdate(
                expectedGeneration: expectedGen,
                sessionID: sessionID,
                isRecording: isRecording,
                armedUntil: armedUntil,
                languageCode: languageCode,
                translationTargetCode: translationTargetCode
            )
        }
    }

    /// Awaits starting or updating the Live Activity directly and returns `true` iff a valid
    /// `.active`/`.stale` Live Activity is live for `sessionID`.
    @discardableResult
    func startOrUpdate(
        sessionID: String,
        isRecording: Bool,
        armedUntil: Date,
        languageCode: String,
        translationTargetCode: String
    ) async -> Bool {
        generation &+= 1
        let expectedGen = generation
        updateTask?.cancel()
        updateTask = nil
        return await performStartOrUpdate(
            expectedGeneration: expectedGen,
            sessionID: sessionID,
            isRecording: isRecording,
            armedUntil: armedUntil,
            languageCode: languageCode,
            translationTargetCode: translationTargetCode
        )
    }

    private func performStartOrUpdate(
        expectedGeneration: UInt64,
        sessionID: String,
        isRecording: Bool,
        armedUntil: Date,
        languageCode: String,
        translationTargetCode: String
    ) async -> Bool {
        guard generation == expectedGeneration, !Task.isCancelled else { return false }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return false }

        let state = VokelKeyboardActivityAttributes.ContentState(
            isRecording: isRecording,
            armedUntil: armedUntil,
            languageCode: languageCode,
            translationTargetCode: translationTargetCode
        )
        let content = ActivityContent(state: state, staleDate: armedUntil)

        let allActivities = Activity<VokelKeyboardActivityAttributes>.activities
        let liveActivities = allActivities.filter {
            $0.activityState == .active || $0.activityState == .stale
        }

        // Only reuse an activity that is genuinely live AND belongs to this exact sessionID.
        if let active = liveActivities.first(where: { $0.attributes.sessionID == sessionID }) {
            currentActivity = active
            for extra in liveActivities where extra.id != active.id {
                await extra.end(nil, dismissalPolicy: .immediate)
            }
            guard generation == expectedGeneration, !Task.isCancelled else { return false }
            await active.update(content)
            return active.activityState == .active || active.activityState == .stale
        }

        // End any leftover live activities from earlier sessions before creating a fresh one.
        currentActivity = nil
        for stale in liveActivities {
            await stale.end(nil, dismissalPolicy: .immediate)
        }
        guard generation == expectedGeneration, !Task.isCancelled else { return false }

        let attributes = VokelKeyboardActivityAttributes(sessionID: sessionID)
        do {
            let activity = try Activity.request(
                attributes: attributes,
                content: content,
                pushType: nil
            )
            if generation != expectedGeneration || Task.isCancelled {
                await activity.end(nil, dismissalPolicy: .immediate)
                return false
            }
            currentActivity = activity
            return true
        } catch {
            currentActivity = nil
            return false
        }
    }

    /// Ends any Live Activity matching a specific `sessionID` (safe even in a freshly cold-launched process).
    func end(sessionID: String) async {
        guard !sessionID.isEmpty else {
            await endAll()
            return
        }
        if currentActivity?.attributes.sessionID == sessionID {
            generation &+= 1
            updateTask?.cancel()
            updateTask = nil
            currentActivity = nil
        }
        for activity in Activity<VokelKeyboardActivityAttributes>.activities where activity.attributes.sessionID == sessionID {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    /// Immediately invalidates any pending update and ends every active or stale VokelKeyboard Live Activity.
    func endAll() async {
        generation &+= 1
        updateTask?.cancel()
        updateTask = nil
        currentActivity = nil
        for activity in Activity<VokelKeyboardActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
}
