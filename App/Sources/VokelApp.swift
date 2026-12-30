import AppIntents
import SwiftUI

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
                    controller.handleDeepLink(url)
                }
                .onAppear {
                    VokelShortcuts.updateAppShortcutParameters()
                    controller.onAppAppear()
                }
                .task {
                    await meetingController.recoverOrphanedSessionsIfNeeded()
                    if !KeyboardSessionServer.shared.isActiveOrArming {
                        await KeyboardLiveActivityManager.shared.endAll()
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
