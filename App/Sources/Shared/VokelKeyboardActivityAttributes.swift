import ActivityKit
import Foundation

/// Shared Live Activity attributes displayed on the Dynamic Island and Lock Screen
/// while VokelKeyboard's offline background audio standby is active.
/// Compiled into both `Vokel` (host app) and `VokelControls` (WidgetKit extension).
struct VokelKeyboardActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var isRecording: Bool
        var armedUntil: Date
        var languageCode: String
        var translationTargetCode: String

        var languageBadge: String {
            let src = languageCode.lowercased() == "auto" ? "AUTO" : languageCode.uppercased()
            let dst = translationTargetCode.lowercased()
            if dst.isEmpty || dst == "off" || (src != "AUTO" && src.lowercased() == dst) {
                return src
            }
            return "\(src) -> \(dst.uppercased())"
        }
    }

    let sessionID: String
}
