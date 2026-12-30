import AppIntents
import Foundation

/// Lightweight cross-target AppIntent used by Vokel's native ControlWidget
/// (Action Button > Controls, Control Center, Lock Screen) to launch Vokel
/// and toggle dictation or drop a meeting marker via `vokel://dictate`.
struct OpenVokelDictationIntent: AppIntent {
    static let title: LocalizedStringResource = "control.dictate.display_name"
    static let isDiscoverable: Bool = false
    static let supportedModes: IntentModes = .foreground(.immediate)

    func perform() async throws -> some IntentResult & OpensIntent {
        guard let url = URL(string: "vokel://dictate") else {
            return .result(opensIntent: OpenURLIntent(URL(string: "vokel://")!))
        }
        return .result(opensIntent: OpenURLIntent(url))
    }
}
