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

    /// Optional opt-in UI test (gated by VOKEL_CAPTURE_KEYBOARD=1) that enables the real VokelKeyboard
    /// system extension in iOS Settings, arms the local bridge in Vokel, and captures VokelKeyboard
    /// live inside Apple Messages for documentation and visual QA.
    @MainActor
    func testCaptureSystemKeyboardInMessages() throws {
        guard ProcessInfo.processInfo.environment["VOKEL_CAPTURE_KEYBOARD"] == "1" else {
            throw XCTSkip("Set VOKEL_CAPTURE_KEYBOARD=1 to run system keyboard capture")
        }

        // 1. Ensure VokelKeyboard is enabled with Full Access in iOS Settings
        if ProcessInfo.processInfo.environment["VOKEL_SKIP_KB_SETTINGS"] != "1" {
            let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
            settings.launch()
            let generalCell = settings.buttons["General"].firstMatch
            if generalCell.waitForExistence(timeout: 4) {
                generalCell.tap()
            } else if settings.staticTexts["General"].firstMatch.waitForExistence(timeout: 2) {
                settings.staticTexts["General"].firstMatch.tap()
            }
            let keyboardCell = settings.staticTexts.matching(NSPredicate(format: "label == %@ OR label == %@", "Keyboard", "Keyboards")).firstMatch
            for _ in 0..<5 where !keyboardCell.isHittable { settings.swipeUp() }
            if keyboardCell.waitForExistence(timeout: 4) {
                keyboardCell.tap()
            }
            sleep(1)
            let keyboardsRow = settings.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Keyboards")).firstMatch
            if keyboardsRow.waitForExistence(timeout: 3) {
                keyboardsRow.tap()
            } else if settings.staticTexts["Keyboards"].firstMatch.waitForExistence(timeout: 2) {
                settings.staticTexts["Keyboards"].firstMatch.tap()
            }
            sleep(1)
            capture("kb_settings_list")
            let vokelExisting = settings.staticTexts["Vokel"].firstMatch
            if !vokelExisting.waitForExistence(timeout: 2) {
                let addBtn = settings.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Add New Keyboard")).firstMatch
                if addBtn.waitForExistence(timeout: 3) {
                    addBtn.tap()
                } else {
                    settings.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "Add New Keyboard")).firstMatch.tap()
                }
                sleep(1)
                capture("kb_settings_add")
                let vokelAdd = settings.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "Vokel")).firstMatch
                if vokelAdd.waitForExistence(timeout: 4) {
                    vokelAdd.tap()
                    sleep(1)
                }
            }
            let vokelRow = settings.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "Vokel")).firstMatch
            if vokelRow.waitForExistence(timeout: 3) {
                vokelRow.tap()
                sleep(1)
                let fullAccessSwitch = settings.switches.firstMatch
                if fullAccessSwitch.waitForExistence(timeout: 3) {
                    let val = (fullAccessSwitch.value as? String) ?? "0"
                    if val != "1" {
                        fullAccessSwitch.coordinate(withNormalizedOffset: CGVector(dx: 0.90, dy: 0.5)).tap()
                        sleep(1)
                        if ((fullAccessSwitch.value as? String) ?? "0") != "1" && !settings.alerts.firstMatch.exists {
                            settings.coordinate(withNormalizedOffset: CGVector(dx: 0.84, dy: 0.184)).tap()
                            sleep(1)
                        }
                        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
                        if settings.alerts.buttons["Allow"].firstMatch.waitForExistence(timeout: 2) {
                            settings.alerts.buttons["Allow"].firstMatch.tap()
                            sleep(1)
                        } else if settings.buttons["Allow"].firstMatch.waitForExistence(timeout: 1) {
                            settings.buttons["Allow"].firstMatch.tap()
                            sleep(1)
                        } else if springboard.alerts.buttons["Allow"].firstMatch.waitForExistence(timeout: 2) {
                            springboard.alerts.buttons["Allow"].firstMatch.tap()
                            sleep(1)
                        }
                    }
                }
                capture("kb_settings_full_access")
            }
        }

        // 2. Launch Vokel, pick Auto FR/EN + -> FR translation in Dictate tab, then arm Vokel Keyboard bridge
        let vokel = XCUIApplication()
        vokel.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        vokel.launch()
        // Pick Auto FR/EN + French translation on Dictate tab so VokelKeyboard displays AUTO + -> FR
        let langButton = vokel.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@ OR label CONTAINS[c] %@", "Français", "English", "Auto")).firstMatch
        if langButton.waitForExistence(timeout: 3) && !langButton.label.contains("Auto") {
            langButton.tap()
            let autoOpt = vokel.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Auto")).firstMatch
            if autoOpt.waitForExistence(timeout: 2) { autoOpt.tap() }
        }
        let trButton = vokel.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@", "Translate", "Traduire")).firstMatch
        if trButton.waitForExistence(timeout: 2) {
            trButton.tap()
            let frOpt = vokel.buttons["Français"].firstMatch
            if frOpt.waitForExistence(timeout: 2) { frOpt.tap() }
        }

        tapTab(at: 2, candidates: ["Settings", "Réglages"], in: vokel)
        let armButton = vokel.buttons["vokel.settings.keyboardArmButton"].firstMatch
        let list = vokel.collectionViews.firstMatch
        for _ in 0..<6 where !armButton.isHittable {
            if list.exists { list.swipeUp() } else { vokel.swipeUp() }
        }
        XCTAssertTrue(armButton.waitForExistence(timeout: 4))
        // Re-arm cleanly so VokelKeyboard picks up the fresh language & translation preferences + 14:5x timer
        if armButton.label.lowercased().contains("stop") || armButton.label.lowercased().contains("couper") {
            armButton.tap()
            sleep(1)
        }
        armButton.tap()
        sleep(2)

        // 3. Open Apple Messages on the built-in fictitious demo thread
        let messages = XCUIApplication(bundleIdentifier: "com.apple.MobileSMS")
        messages.terminate()
        messages.launch()
        sleep(1)
        let demoThread = messages.cells.firstMatch
        if demoThread.waitForExistence(timeout: 5) {
            demoThread.tap()
            sleep(1)
        }
        let textField = messages.textFields.firstMatch
        let textView = messages.textViews.firstMatch
        let composer = textField.waitForExistence(timeout: 3) ? textField : textView
        if composer.exists {
            composer.tap()
            sleep(1)
        }

        func dismissKeyboardTipIfPresent() {
            for _ in 0..<3 {
                let continueBtn = messages.buttons["Continue"].firstMatch
                if continueBtn.waitForExistence(timeout: 1) && continueBtn.isHittable {
                    continueBtn.tap()
                    sleep(1)
                } else {
                    break
                }
            }
        }
        dismissKeyboardTipIfPresent()

        func sendMessageText(_ text: String) {
            guard composer.exists else { return }
            composer.tap()
            composer.typeText(text)
            sleep(1)
            let sendBtn = messages.buttons["sendButton"].firstMatch
            let sendByLabel = messages.buttons["Send"].firstMatch
            if sendBtn.exists && sendBtn.isHittable {
                sendBtn.tap()
                sleep(1)
            } else if sendByLabel.exists && sendByLabel.isHittable {
                sendByLabel.tap()
                sleep(1)
            }
        }

        // If VokelKeyboard is already open from a previous session, switch temporarily to QWERTY to enter demo bubbles
        let hasSystemKeys = messages.keys["q"].exists || messages.keys["a"].exists || messages.keys["Q"].exists || messages.keys["A"].exists
        if !hasSystemKeys {
            let g = messages.buttons["Next keyboard"].firstMatch
            if g.exists && g.isHittable { g.tap() }
            else { messages.coordinate(withNormalizedOffset: CGVector(dx: 0.105, dy: 0.945)).tap() }
            sleep(1)
        }

        // Send any leftover draft first so composer is empty, then send two clean fictitious bubbles + one draft
        if composer.exists {
            let currentText = (composer.value as? String) ?? ""
            if !currentText.isEmpty && currentText != "iMessage" && currentText != "Text Message" {
                let sendBtn = messages.buttons["sendButton"].firstMatch
                let sendByLabel = messages.buttons["Send"].firstMatch
                if sendBtn.exists && sendBtn.isHittable { sendBtn.tap(); sleep(1) }
                else if sendByLabel.exists && sendByLabel.isHittable { sendByLabel.tap(); sleep(1) }
            }
            sendMessageText("Just finished the Q4 review. Sending the action items now.")
            sendMessageText("Dictated completely offline, even in airplane mode.")
            composer.tap()
            sleep(1)
            composer.typeText("Ready to share the translated recap right from this keyboard.")
            sleep(1)
        }

        // 4. Switch to VokelKeyboard (long-press Globe -> "Vokel") if not already showing
        dismissKeyboardTipIfPresent()
        if messages.keys["q"].exists || messages.keys["a"].exists || messages.keys["Q"].exists || messages.keys["A"].exists {
            let globe = messages.buttons["Next keyboard"].firstMatch
            if globe.exists && globe.isHittable {
                globe.press(forDuration: 1.0)
            } else {
                messages.coordinate(withNormalizedOffset: CGVector(dx: 0.105, dy: 0.945)).press(forDuration: 1.0)
            }
            sleep(1)

            let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            let vokelMenuItemMsg = messages.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "Vokel")).firstMatch
            let vokelMenuBtnMsg = messages.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Vokel")).firstMatch
            let vokelMenuItemSB = springboard.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "Vokel")).firstMatch
            let vokelMenuBtnSB = springboard.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Vokel")).firstMatch

            if vokelMenuItemMsg.exists {
                vokelMenuItemMsg.tap()
            } else if vokelMenuBtnMsg.exists {
                vokelMenuBtnMsg.tap()
            } else if vokelMenuItemSB.exists {
                vokelMenuItemSB.tap()
            } else if vokelMenuBtnSB.exists {
                vokelMenuBtnSB.tap()
            }
        }
        sleep(3)
        dismissKeyboardTipIfPresent()
        capture("kb_ready")

        // Tap the center Dictate capsule to capture LIVE recording state as well
        messages.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.83)).tap()
        sleep(2)
        capture("kb_live")
    }
}
