import XCTest

final class VokelUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func capture(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        if let dir = ProcessInfo.processInfo.environment["TD_QA_SCREENSHOT_DIR"], !dir.isEmpty {
            let folder = URL(fileURLWithPath: dir, isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let prefix = ProcessInfo.processInfo.environment["TD_QA_PREFIX"] ?? "sim"
            let dest = folder.appendingPathComponent("\(prefix)_\(name).png")
            try? shot.pngRepresentation.write(to: dest)
        }
    }

    private func tapTab(at index: Int, candidates: [String], in app: XCUIApplication) {
        let tabBarButtons = app.tabBars.buttons
        if tabBarButtons.count > index {
            let btn = tabBarButtons.element(boundBy: index)
            if btn.exists && btn.isHittable {
                btn.tap()
                return
            }
        }
        for label in candidates {
            let btn = app.buttons[label].firstMatch
            if btn.exists && btn.isHittable {
                btn.tap()
                return
            }
        }
        XCTFail("Could not locate tab \(index) among \(candidates)")
    }

    @MainActor
    func testCoreNavigationAndMeetingSetupFlow() throws {
        let app = XCUIApplication()
        if let lang = ProcessInfo.processInfo.environment["VOKEL_UI_LANG"], !lang.isEmpty {
            app.launchArguments += ["-AppleLanguages", "(\(lang))", "-AppleLocale", lang]
        }
        app.launch()

        // 1. Dictate main screen
        let dictateButton = app.buttons["vokel.dictate.recordButton"]
        XCTAssertTrue(dictateButton.waitForExistence(timeout: 6), "Expected main dictate button on launch")
        capture("01_dicter")

        // 2. Open Meeting Setup Sheet from Dicter dock and cancel back cleanly
        let meetingButton = app.buttons["vokel.dictate.meetingButton"]
        XCTAssertTrue(meetingButton.waitForExistence(timeout: 3), "Expected Meeting entry button in dock")
        meetingButton.tap()
        let cancelBtn = app.buttons["vokel.meetingSetup.cancel"].firstMatch
        XCTAssertTrue(cancelBtn.waitForExistence(timeout: 4), "Expected MeetingSetupSheet to open")
        capture("02_meeting_setup")
        cancelBtn.tap()
        XCTAssertTrue(dictateButton.waitForExistence(timeout: 4), "Expected clean return to Dictate after cancelling sheet")

        // 3. Switch to History tab (index 1)
        tapTab(at: 1, candidates: ["History", "Historique", "Historial", "Verlauf", "Cronologia", "Histórico"], in: app)
        sleep(1)
        capture("03_historique")

        // 3b. Open Import Recording sheet from History toolbar and inspect layout
        let importButton = app.buttons["vokel.history.importButton"].firstMatch
        XCTAssertTrue(importButton.waitForExistence(timeout: 3), "Expected Import button in History toolbar")
        importButton.tap()
        let importPkgBtn = app.buttons["vokel.import.packageButton"].firstMatch
        XCTAssertTrue(importPkgBtn.waitForExistence(timeout: 4), "Expected ImportRecordingView sheet to open")
        XCTAssertTrue(app.buttons["vokel.import.audioButton"].firstMatch.exists)
        XCTAssertTrue(app.buttons["vokel.import.submitButton"].firstMatch.exists)
        capture("03b_import_sheet")
        let importCancelBtn = app.buttons["vokel.import.cancelButton"].firstMatch
        XCTAssertTrue(importCancelBtn.waitForExistence(timeout: 3))
        importCancelBtn.tap()
        XCTAssertTrue(importButton.waitForExistence(timeout: 4), "Expected clean return to History after dismissing Import sheet")

        // 4. Open seeded meeting record and inspect RecordDetailView + MeetingPrepareSheet
        let meetingQuery = ProcessInfo.processInfo.environment["VOKEL_MEETING_QUERY"] ?? "Comité produit"
        let seededMeeting = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", meetingQuery)).firstMatch
        if seededMeeting.waitForExistence(timeout: 2) {
            seededMeeting.tap()
            let summaryHeading = app.staticTexts["vokel.detail.summaryHeading"]
            XCTAssertTrue(summaryHeading.waitForExistence(timeout: 4), "Tapping a meeting row must open RecordDetailView")
            capture("04_detail_report")

            // Scroll down inside Minutes pane to capture Per-Participant synthesis, Recommendations & Action timestamps
            app.swipeUp()
            sleep(1)
            capture("04b_detail_participants")
            app.swipeUp()
            sleep(1)
            capture("04b2_detail_actions")
            app.swipeDown()
            app.swipeDown()

            // Open MeetingPrepareSheet (Participants, Voices & Refinement) via More options menu
            let moreBtn = app.buttons.matching(NSPredicate(format: "label IN %@", ["More options", "Plus d’options", "Plus d'options", "Más opciones", "Weitere Optionen", "Altre opzioni", "Mais opções"])).firstMatch
            if moreBtn.waitForExistence(timeout: 2) && moreBtn.isHittable {
                moreBtn.tap()
                let prepareItem = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@", "Voices", "voix")).firstMatch
                if prepareItem.waitForExistence(timeout: 3) && prepareItem.isHittable {
                    prepareItem.tap()
                    let participantsField = app.textFields["vokel.prepare.participantsField"].firstMatch
                    if participantsField.waitForExistence(timeout: 4) {
                        capture("04c_prepare_diarization")
                    }
                    let closePrepareBtn = app.buttons["vokel.prepare.closeButton"].firstMatch
                    if closePrepareBtn.waitForExistence(timeout: 2) && closePrepareBtn.isHittable {
                        closePrepareBtn.tap()
                        sleep(1)
                    }
                }
            }

            // Switch to Transcript pane on segmented picker (second segment)
            let segmented = app.segmentedControls["vokel.detail.panePicker"]
            if segmented.exists && segmented.buttons.count >= 2 {
                let transcriptBtn = segmented.buttons.element(boundBy: 1)
                if transcriptBtn.isHittable {
                    transcriptBtn.tap()
                    sleep(1)
                    capture("05_detail_transcript")
                }
            }

            // Navigate back on compact iPhone if a Back button exists
            let backBtn = app.navigationBars.buttons.element(boundBy: 0)
            if backBtn.exists && backBtn.isHittable && !app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", meetingQuery)).firstMatch.exists {
                backBtn.tap()
            }
        }

        // Optional: resume a seeded bilingual dictation into Dictate so bilingual + TTS + armed keyboard screenshot is populated
        if let dictQuery = ProcessInfo.processInfo.environment["VOKEL_RESUME_DICTATION_QUERY"], !dictQuery.isEmpty {
            let seededDict = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", dictQuery)).firstMatch
            if seededDict.waitForExistence(timeout: 2) {
                seededDict.tap()
                let moreBtn = app.buttons.matching(NSPredicate(format: "label IN %@", ["More options", "Plus d’options", "Plus d'options"])).firstMatch
                if moreBtn.waitForExistence(timeout: 3) && moreBtn.isHittable {
                    moreBtn.tap()
                    let resumeBtn = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@", "Resume", "Reprendre")).firstMatch
                    if resumeBtn.waitForExistence(timeout: 3) && resumeBtn.isHittable {
                        resumeBtn.tap()
                        sleep(1)
                    }
                }
            }
        }

        // 5. Switch to Settings tab (index 2)
        tapTab(at: 2, candidates: ["Settings", "Réglages", "Ajustes", "Einstellungen", "Impostazioni", "Ajustes"], in: app)
        sleep(1)
        capture("06_reglages")

        // 6. Enable bilingual translation on Dictate, arm Vokel Keyboard from Settings, and assert zero safe-area overlap
        let armButton = app.buttons["vokel.settings.keyboardArmButton"].firstMatch
        let list = app.collectionViews.firstMatch
        for _ in 0..<6 where !armButton.isHittable {
            if list.exists { list.swipeUp() } else { app.swipeUp() }
        }
        XCTAssertTrue(armButton.waitForExistence(timeout: 3), "Expected Vokel Keyboard arm button in Settings")

        // Ensure English translation is also enabled in Settings if visible, or arm keyboard directly
        armButton.tap()
        let stopBannerBtn = app.buttons["vokel.dictate.keyboardStopButton"].firstMatch
        tapTab(at: 0, candidates: ["Dictate", "Dicter", "Dictar", "Diktieren", "Detta", "Ditar"], in: app)

        // Enable English translation on Dictate to reproduce the exact bilingual + armed-banner layout
        let targetMenu = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@", "Traduire", "Translate")).firstMatch
        if targetMenu.waitForExistence(timeout: 2) && targetMenu.isHittable {
            targetMenu.tap()
            let englishOption = app.buttons["English"].firstMatch
            if englishOption.waitForExistence(timeout: 2) && englishOption.isHittable {
                englishOption.tap()
            }
        }

        let banner = app.otherElements["vokel.dictate.keyboardBanner"].firstMatch
        if banner.waitForExistence(timeout: 4) {
            capture("07_dicter_keyboard_armed")
            let navBar = app.navigationBars.firstMatch
            let tabBar = app.tabBars.firstMatch
            let langBar = app.otherElements["vokel.dictate.languageBar"].firstMatch
            XCTAssertTrue(langBar.exists, "Language bar must remain present")
            XCTAssertLessThan(banner.frame.height, 90, "Keyboard armed banner must stay compact (got \(banner.frame.height) pt)")
            if navBar.exists {
                XCTAssertGreaterThanOrEqual(
                    langBar.frame.minY,
                    navBar.frame.maxY - 2,
                    "Language bar must never overlap the navigation bar while keyboard banner is active"
                )
            }
            if tabBar.exists && tabBar.frame.minY > app.frame.midY {
                XCTAssertLessThanOrEqual(
                    dictateButton.frame.maxY,
                    tabBar.frame.minY + 2,
                    "Mic button must never overlap the bottom tab bar while keyboard banner is active"
                )
            }
            if stopBannerBtn.exists && stopBannerBtn.isHittable {
                stopBannerBtn.tap()
            }
        }
    }
}
