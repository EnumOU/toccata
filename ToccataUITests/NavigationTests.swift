import XCTest

@MainActor
final class NavigationTests: XCTestCase {
    private func launch() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.buttons["Sign In"].waitForExistence(timeout: 15))
        return app
    }

    func testSwitchSignInMethods() {
        let app = launch()
        app.buttons["Sign In"].tap()
        XCTAssertTrue(app.secureTextFields.firstMatch.waitForExistence(timeout: 5))
        func selectMethod(_ title: String) {
            // AdaptivePicker becomes a menu at larger text sizes.
            let menu = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Sign-In Method'")).firstMatch
            if menu.exists { menu.tap() }
            let option = app.buttons[title].firstMatch
            XCTAssertTrue(option.waitForExistence(timeout: 5))
            option.tap()
        }
        selectMethod("Quick Connect")
        let generate = app.buttons["Generate Code"]
        XCTAssertTrue(generate.waitForExistence(timeout: 5))
        XCTAssertFalse(generate.isEnabled)
        XCTAssertFalse(app.secureTextFields.firstMatch.exists)
        selectMethod("Password")
        XCTAssertTrue(app.secureTextFields.firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(generate.exists)
    }

    func testOpenAccountFromSettings() {
        let app = launch()
        app.buttons["Settings"].tap()
        let account = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Jellyfin Account'")).firstMatch
        XCTAssertTrue(account.waitForExistence(timeout: 5))
        account.tap()
        XCTAssertTrue(app.textFields["Username"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.secureTextFields.firstMatch.exists)
    }

    func testIndependentQualitySettingsSurviveRelaunch() {
        let app = launch()
        func openQuality() {
            app.buttons["Settings"].tap()
            let quality = app.buttons["Playback Quality"]
            XCTAssertTrue(quality.waitForExistence(timeout: 5))
            quality.tap()
        }
        func qualityPicker(_ label: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label + ", ")).firstMatch
        }
        let choices = [("Wi-Fi", "256 kbps"), ("Cellular", "128 kbps"), ("Downloads", "320 kbps")]
        openQuality()
        for (label, value) in choices {
            let picker = qualityPicker(label)
            XCTAssertTrue(picker.waitForExistence(timeout: 5))
            picker.tap()
            let choice = app.buttons[value]
            XCTAssertTrue(choice.waitForExistence(timeout: 5))
            choice.tap()
        }
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 10))
        openQuality()
        for (label, value) in choices {
            let picker = qualityPicker(label)
            XCTAssertTrue(picker.waitForExistence(timeout: 5))
            XCTAssertEqual(picker.label, "\(label), \(value)")
        }
    }

    func testEqualizerAndNormalizationControls() throws {
        let app = launch()
        app.buttons["Settings"].tap()
        let settings = app.buttons["Equalizer & Gain"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        let normalization = app.switches["Jellyfin Track Normalization"].firstMatch
        XCTAssertTrue(normalization.waitForExistence(timeout: 5))
        let toggle = normalization.switches.firstMatch
        let control = toggle.exists ? toggle : normalization
        let original = try XCTUnwrap(normalization.value as? String)
        XCTAssertTrue(original == "0" || original == "1")
        for value in [original == "0" ? "1" : "0", original] {
            control.tap()
            // The accessibility value follows the switch animation.
            let expected = NSPredicate(format: "label == %@ AND value == %@", normalization.label, value)
            XCTAssertTrue(app.switches.matching(expected).firstMatch.waitForExistence(timeout: 5))
        }
        let save = app.buttons["Save Preset…"]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        save.tap()
        XCTAssertTrue(app.buttons["Cancel"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Save"].isEnabled)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(save.waitForExistence(timeout: 5))
    }

    func testLibraryAndDownloadTransfers() {
        let app = launch()
        let tabs = app.tabBars
        if tabs.buttons["Library"].exists {
            tabs.buttons["Library"].tap()
            XCTAssertTrue(app.staticTexts["No albums"].waitForExistence(timeout: 5))
            tabs.buttons["Downloads"].tap()
        } else {
            // In portrait, iPad may collapse the sidebar after each selection.
            func select(_ title: String) {
                let item = app.staticTexts[title].firstMatch
                if !item.isHittable { app.buttons["Show Sidebar"].firstMatch.tap() }
                XCTAssertTrue(item.waitForExistence(timeout: 5))
                item.tap()
            }
            select("Albums")
            XCTAssertTrue(app.staticTexts["No albums"].waitForExistence(timeout: 5))
            select("Downloads")
        }
        let transfers = app.buttons["Transfers"].firstMatch
        XCTAssertTrue(transfers.waitForExistence(timeout: 5))
        transfers.tap()
        XCTAssertTrue(app.staticTexts["No Downloads"].waitForExistence(timeout: 5))
    }
}
