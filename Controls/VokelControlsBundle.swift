import AppIntents
import SwiftUI
import WidgetKit

@main
struct VokelControlsBundle: WidgetBundle {
    var body: some Widget {
        VokelDictateControl()
    }
}

struct VokelDictateControl: ControlWidget {
    static let kind = "ca.gth.vokel.controls.dictate"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: OpenVokelDictationIntent()) {
                Label {
                    Text("control.dictate.title")
                } icon: {
                    Image(systemName: "waveform")
                }
            }
        }
        .displayName("control.dictate.display_name")
        .description("control.dictate.description")
    }
}
