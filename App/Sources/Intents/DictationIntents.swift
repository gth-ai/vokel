import AppIntents
import Foundation

struct ToggleDictationIntent: AppIntent {
    static let title: LocalizedStringResource = "Dictate with Vokel"
    static let description = IntentDescription("Opens Vokel and starts or stops local voice dictation. During an active meeting, drops a timestamped marker.")
    static let supportedModes: IntentModes = .foreground(.immediate)

    @MainActor
    func perform() async throws -> some IntentResult {
        if MeetingController.shared.isActive {
            MeetingController.shared.addMarker()
            return .result()
        }
        await DictationController.shared.toggleRecording()
        return .result()
    }
}

struct CopyLastDictationIntent: AppIntent {
    static let title: LocalizedStringResource = "Copy Last Transcript"
    static let description = IntentDescription("Copies the most recent Vokel transcript, translation, or summary to the clipboard.")
    static let supportedModes: IntentModes = .background

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let controller = DictationController.shared
        let latest = controller.history.records.first
        let text = latest?.meetingReport?.executiveSummary
            ?? latest?.translatedText
            ?? latest?.text
            ?? controller.transcript
        controller.copyText(text)
        return .result(value: text)
    }
}

struct VokelShortcuts: AppShortcutsProvider {
    static let shortcutTileColor: ShortcutTileColor = .yellow

    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ToggleDictationIntent(),
            phrases: [
                "Dictate with \(.applicationName)",
                "Start dictation in \(.applicationName)"
            ],
            shortTitle: "Dictate",
            systemImageName: "waveform"
        )
        AppShortcut(
            intent: ToggleKeyboardStandbyIntent(),
            phrases: [
                "Activate \(.applicationName) keyboard",
                "Toggle \(.applicationName) keyboard"
            ],
            shortTitle: "Keyboard Voice",
            systemImageName: "keyboard.badge.ellipsis"
        )
        AppShortcut(
            intent: CopyLastDictationIntent(),
            phrases: [
                "Copy last transcript in \(.applicationName)"
            ],
            shortTitle: "Copy Transcript",
            systemImageName: "doc.on.doc"
        )
    }
}
