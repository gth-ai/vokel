import SwiftUI

enum AppTab: Hashable {
    case dictate
    case history
    case settings
}

struct RootTabView: View {
    @Bindable var controller: DictationController
    @Bindable var meetingController: MeetingController
    @State private var selectedTab: AppTab = .dictate
    @State private var historyNavigationPath: [UUID] = []
    @State private var iPadSelectedRecordID: UUID?
    @State private var showingMeetingSetup = false

    var body: some View {
        TabView(selection: $selectedTab) {
            DictateView(
                controller: controller,
                meetingController: meetingController,
                onOpenMeetingSetup: {
                    showingMeetingSetup = true
                },
                onOpenActiveRecordDetail: { id in
                    openRecordInHistory(id)
                }
            )
            .tabItem {
                Label(L10n.tr("tab.dictate"), systemImage: "waveform")
            }
            .tag(AppTab.dictate)

            HistoryView(
                controller: controller,
                meetingController: meetingController,
                navigationPath: $historyNavigationPath,
                selectedRecordID: $iPadSelectedRecordID,
                onResumeInDictate: { record in
                    controller.loadHistoryRecord(record)
                    selectedTab = .dictate
                }
            )
            .tabItem {
                Label(L10n.tr("tab.history"), systemImage: "clock.arrow.circlepath")
            }
            .tag(AppTab.history)

            SettingsView(controller: controller)
                .tabItem {
                    Label(L10n.tr("tab.settings"), systemImage: "slider.horizontal.3")
                }
                .tag(AppTab.settings)
        }
        .onChange(of: controller.phase) { _, newPhase in
            if newPhase == .starting || newPhase == .recording {
                selectedTab = .dictate
            }
        }
        .sheet(isPresented: $showingMeetingSetup) {
            MeetingSetupSheet(meetingController: meetingController)
        }
        .fullScreenCover(isPresented: Binding(
            get: { meetingController.isActive },
            set: { _ in }
        )) {
            MeetingRecordingView(
                meetingController: meetingController,
                onMeetingSaved: { recordID in
                    openRecordInHistory(recordID)
                }
            )
        }
    }

    private func openRecordInHistory(_ recordID: UUID) {
        selectedTab = .history
        iPadSelectedRecordID = recordID
        historyNavigationPath = [recordID]
    }
}
