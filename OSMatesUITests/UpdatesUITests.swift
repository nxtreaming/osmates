import XCTest

// The `make uitest` build has no Sparkle key, so it never checks for updates (ADR-0083).
final class UpdatesUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        app = await UITestSupport.launch()
    }

    override func tearDown() async throws {
        await app?.terminate()
    }

    @MainActor
    func testADebugBuildDoesNotCheckForUpdates() throws {
        let menu = app.menuBars.menuBarItems["OSMates"]
        menu.click()
        let check = menu.menuItems["Check for Updates…"]
        XCTAssertTrue(check.waitForExistence(timeout: 5))
        XCTAssertFalse(check.isEnabled)
        app.typeKey(.escape, modifierFlags: [])

        app.typeKey(",", modifierFlags: .command)
        let updates = app.toolbars.buttons["Updates"]
        XCTAssertTrue(updates.waitForExistence(timeout: 10))
        updates.click()
        XCTAssertTrue(element("settings.updates.unavailable").waitForExistence(timeout: 5))
        for control in [
            "settings.updates.automaticChecks", "settings.updates.automaticDownloads", "settings.updates.betaVersions",
            "settings.updates.checkNow",
        ] {
            XCTAssertTrue(element(control).exists, control)
            XCTAssertFalse(element(control).isEnabled, control)
        }
    }

    // A toggle in a grouped form is a switch or a checkbox, depending on its style.
    @MainActor
    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }
}
