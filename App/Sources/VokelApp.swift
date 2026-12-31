import AppIntents
import SwiftUI
import WidgetKit

@main
struct VokelApp: App {
    @State private var controller = DictationController.shared
    @State private var meetingController = MeetingController.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        VokelShortcuts.updateAppShortcutParameters()
    }

    private var resolvedColorScheme: ColorScheme? {
        switch controller.themeMode {
        case .dark: return .dark
        case .light: return .light
        case .system: return nil
        }
    }

    var body: some Scene {
        WindowGroup {
            RootTabView(controller: controller, meetingController: meetingController)
                .tint(DesignTokens.Colors.accent)
                .preferredColorScheme(resolvedColorScheme)
                .onOpenURL { url in
                    controller.handleIncomingURL(url)
                }
                .onAppear {
                    VokelShortcuts.updateAppShortcutParameters()
                    controller.onAppAppear()
                }
                .task {
                    VokelTransferService.cleanupStaleTemporaryFiles()
                    await meetingController.recoverOrphanedSessionsIfNeeded()
                    meetingController.purgeOrphanedCheckpoints()
                    if !KeyboardSessionServer.shared.isActiveOrArming {
                        _ = VokelSharedKeychain.updateSession { snap in
                            snap.port = 0
                            snap.token = ""
                            snap.armedUntilEpoch = 0
                        }
                        await KeyboardLiveActivityManager.shared.endAll()
                        ControlCenter.shared.reloadControls(ofKind: "ca.gth.vokel.controls.keyboard")
                    }
                }
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .active {
                        controller.onReturnToForeground()
                        meetingController.onReturnToForeground()
                    }
                }
        }
    }
}
