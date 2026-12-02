import XCTest

// The `make uitest` build has no Sparkle key, so it never checks for updates (ADR-0083), and its Updates pane shows
// every control, Include beta versions too, disabled (ADR-0216).
final class UpdatesUITests: UITestCase {
    private var app: XCUIApplication!

    override func tearDown() async throws {
        await app?.terminate()
    }

    @MainActor
    func testADebugBuildDoesNotCheckForUpdates() throws {
        app = UITestSupport.launch()
        let menu = app.menuBars.menuBarItems["OSMates"]
        menu.click()
        let check = menu.menuItems["Check for Updates…"]
        XCTAssertTrue(check.waitForExistence(timeout: 5))
        XCTAssertFalse(check.isEnabled)
        app.typeKey(.escape, modifierFlags: [])

        SettingsUITestSupport.open("Updates", in: app)
        XCTAssertTrue(element("settings.updates.unavailable").waitForExistence(timeout: 5))
        for control in [
            "settings.updates.automaticChecks", "settings.updates.automaticDownloads", "settings.updates.betaVersions",
            "settings.updates.checkNow",
        ] {
            XCTAssertTrue(element(control).exists, control)
            XCTAssertFalse(element(control).isEnabled, control)
        }
        XCTAssertEqual(UITestSupport.text(of: element("settings.updates.lastChecked")), "Never")
    }

    // A toggle in a grouped form is a switch or a checkbox, depending on its style.
    @MainActor
    private func element(_ identifier: String) -> XCUIElement {
        SettingsUITestSupport.element(identifier, in: app)
    }
}
