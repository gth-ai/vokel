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
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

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
        .onChange(of: controller.pendingOpenedRecordID, initial: true) { _, newID in
            guard let recordID = newID else { return }
            controller.pendingOpenedRecordID = nil
            showingMeetingSetup = false
            openRecordInHistory(recordID)
        }
        .alert(
            L10n.tr("transfer.error.alert_title"),
            isPresented: Binding(
                get: { controller.importErrorMessage != nil },
                set: { if !$0 { controller.importErrorMessage = nil } }
            )
        ) {
            Button(L10n.tr("common.ok"), role: .cancel) {
                controller.importErrorMessage = nil
            }
        } message: {
            Text(controller.importErrorMessage ?? "")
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
        if horizontalSizeClass == .regular {
            iPadSelectedRecordID = recordID
            historyNavigationPath = []
        } else {
            iPadSelectedRecordID = nil
            historyNavigationPath = [recordID]
        }
    }
}
