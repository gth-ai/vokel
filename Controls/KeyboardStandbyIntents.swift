import AppIntents
import Foundation
import WidgetKit

/// Localized error surfaced by Control Center, Action Button, or Shortcuts when background arming fails.
struct KeyboardStandbyIntentError: Error, CustomLocalizedStringResourceConvertible {
    let message: String
    var localizedStringResource: LocalizedStringResource {
        LocalizedStringResource(stringLiteral: message)
    }
}

/// Background audio intent (`AudioRecordingIntent`) exposed via Control Center, Action Button,
/// Lock Screen Controls, and Shortcuts so VokelKeyboard can be armed or disarmed from ANY app
/// (Telegram, WhatsApp, Mail, Notes, Safari, etc.) without switching into Vokel.
///
/// Compiled into both `Vokel` (`-DVOKEL_APP`) and `VokelControls`. Because it conforms to
/// `AudioRecordingIntent`, iOS routes `perform()` directly to the main `Vokel` app process
/// in the background and requires an active Live Activity on the Dynamic Island.
struct ToggleKeyboardStandbyIntent: AudioRecordingIntent {
    static let title: LocalizedStringResource = "control.keyboard.display_name"
    static let description = IntentDescription("control.keyboard.description")
    static let isDiscoverable: Bool = true
    static let supportedModes: IntentModes = .background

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
            await KeyboardLiveActivityManager.shared.endAll()
            let detail = server.lastErrorMessage ?? L10n.tr("keyboard.error.live_activity_required")
            throw KeyboardStandbyIntentError(message: detail)
        }
        #endif
        return .result()
    }
}

/// Interactive Live Activity intent attached to the Dynamic Island / Lock Screen Stop button.
/// Carries `sessionID` so a delayed tap from an older Live Activity never disarms a newer session,
/// while still ending orphaned Live Activities cleanly even in a freshly launched process.
struct StopKeyboardStandbyIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "control.keyboard.stop_title"
    static let isDiscoverable: Bool = false
    static let supportedModes: IntentModes = .background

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
        #endif
        return .result()
    }
}
