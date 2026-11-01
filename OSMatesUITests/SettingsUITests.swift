import XCTest

// The Settings window opens at the tab it kept; a kept tab it no longer has opens General (ADR-0141).
final class SettingsUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
    }

    override func tearDown() async throws {
        await app?.terminate()
    }

    // Through the argument domain, which writes nothing to the person's defaults.
    @MainActor
    func testAKeptTabThatIsGoneOpensGeneral() throws {
        app = UITestSupport.application()
        app.launchArguments += ["-SettingsPane", "license"]
        app.launch()
        XCTAssertTrue(app.buttons["toolbar.newMachine"].waitForExistence(timeout: 30))

        app.typeKey(",", modifierFlags: .command)

        XCTAssertTrue(app.toolbars.buttons["Privacy"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.toolbars.buttons["License"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["settings.menuBarExtra"].waitForExistence(timeout: 5))
    }
}
