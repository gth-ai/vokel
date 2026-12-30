import AppIntents
import Foundation
import os
import WidgetKit

/// Localized error surfaced by Control Center, Action Button, or Shortcuts when background arming fails.
struct KeyboardStandbyIntentError: Error, CustomLocalizedStringResourceConvertible {
    let message: String
    var localizedStringResource: LocalizedStringResource {
        LocalizedStringResource(stringLiteral: message)
    }
}

private let keyboardIntentLog = Logger(subsystem: "ca.gth.vokel", category: "KeyboardIntent")

/// Control Center / Action Button toggle intent (`SetValueIntent` + `AudioRecordingIntent` + `LiveActivityIntent`).
/// Conforming to both `AudioRecordingIntent` and `LiveActivityIntent` (plus `allowedExecutionTargets = .main` on iOS 27+)
/// ensures iOS executes `perform()` strictly in the main `Vokel` process in the background AND authorizes
/// starting the Dynamic Island Live Activity without opening Vokel to the foreground.
struct SetKeyboardStandbyIntent: SetValueIntent, AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "control.keyboard.display_name"
    static let description = IntentDescription("control.keyboard.description")
    static let isDiscoverable: Bool = false
    static let supportedModes: IntentModes = .background

    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @Parameter(title: "control.keyboard.title")
    var value: Bool

    init() {
        self.value = true
    }

    init(value: Bool) {
        self.value = value
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if VOKEL_APP
        let server = KeyboardSessionServer.shared
        if !value {
            keyboardIntentLog.info("SetKeyboardStandbyIntent(false): disarming in main app")
            await server.disarmSession()
            await KeyboardLiveActivityManager.shared.endAll()
            ControlCenter.shared.reloadControls(ofKind: "ca.gth.vokel.controls.keyboard")
            return .result()
        }

        keyboardIntentLog.info("SetKeyboardStandbyIntent(true): arming in main app background")
        let armed = await server.armSession(
            startAudioStandby: true,
            allowStoppingHostRecording: false,
            requireLiveActivity: true
        )
        ControlCenter.shared.reloadControls(ofKind: "ca.gth.vokel.controls.keyboard")
        if !armed {
            let detail = server.lastErrorMessage ?? L10n.tr("keyboard.error.live_activity_required")
            keyboardIntentLog.error("SetKeyboardStandbyIntent(true) failed: \(detail, privacy: .public)")
            throw KeyboardStandbyIntentError(message: detail)
        }
        keyboardIntentLog.info("SetKeyboardStandbyIntent(true) succeeded on port \(server.currentPort)")
        return .result()
        #else
        keyboardIntentLog.error("SetKeyboardStandbyIntent unexpectedly executed in extension process")
        if !ProcessInfo.processInfo.processName.isEmpty {
            throw KeyboardStandbyIntentError(message: "Vokel must execute background audio arming in the main app process.")
        }
        return .result()
        #endif
    }
}

/// Parameterless toggle intent for Shortcuts, Siri, and Action Button > Shortcuts.
struct ToggleKeyboardStandbyIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "control.keyboard.display_name"
    static let description = IntentDescription("control.keyboard.description")
    static let isDiscoverable: Bool = true
    static let supportedModes: IntentModes = .background

    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if VOKEL_APP
        let server = KeyboardSessionServer.shared
        if server.isActiveOrArming {
            await server.disarmSession()
            await KeyboardLiveActivityManager.shared.endAll()
            ControlCenter.shared.reloadControls(ofKind: "ca.gth.vokel.controls.keyboard")
            return .result()
        }

        let armed = await server.armSession(
            startAudioStandby: true,
            allowStoppingHostRecording: false,
            requireLiveActivity: true
        )
        ControlCenter.shared.reloadControls(ofKind: "ca.gth.vokel.controls.keyboard")
        if !armed {
            let detail = server.lastErrorMessage ?? L10n.tr("keyboard.error.live_activity_required")
            throw KeyboardStandbyIntentError(message: detail)
        }
        return .result()
        #else
        if !ProcessInfo.processInfo.processName.isEmpty {
            throw KeyboardStandbyIntentError(message: "Vokel must execute background audio arming in the main app process.")
        }
        return .result()
        #endif
    }
}

/// Interactive Live Activity intent attached to the Dynamic Island / Lock Screen Stop button.
/// Carries `sessionID` so a delayed tap from an older Live Activity never disarms a newer session,
/// while still ending orphaned Live Activities cleanly even in a freshly launched process.
struct StopKeyboardStandbyIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "control.keyboard.stop_title"
    static let isDiscoverable: Bool = false
    static let supportedModes: IntentModes = .background

    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @Parameter(title: "Session ID")
    var sessionID: String

    init() {
        self.sessionID = ""
    }

    init(sessionID: String) {
        self.sessionID = sessionID
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if VOKEL_APP
        let server = KeyboardSessionServer.shared
        // Always dismiss the clicked Live Activity (including orphans after an OS kill/restart).
        await KeyboardLiveActivityManager.shared.end(sessionID: sessionID)
        // Only disarm the active audio server if this Stop tap matches the active session (or legacy empty ID).
        if server.isActiveOrArming && (sessionID.isEmpty || server.activeSessionID == sessionID) {
            await server.disarmSession()
        }
        ControlCenter.shared.reloadControls(ofKind: "ca.gth.vokel.controls.keyboard")
        return .result()
        #else
        return .result()
        #endif
    }
}
