import XCTest

// The Settings window's panes in order, the tab it kept, General's background service and the Agents tab, which holds
// the library's Apps until Settings > Agents takes them (ADR-0141, ADR-0155).
final class SettingsUITests: UITestCase {
    private var app: XCUIApplication!
    private var home: URL?

    override func tearDown() async throws {
        await app?.terminate()
        if let home {
            try? FileManager.default.removeItem(at: home)
        }
    }

    @MainActor
    private func element(_ identifier: String) -> XCUIElement {
        SettingsUITestSupport.element(identifier, in: app)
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
        XCTAssertTrue(element("settings.menuBarExtra").waitForExistence(timeout: 5))
    }

    @MainActor
    func testThePanesAreInOrder() throws {
        app = UITestSupport.launch()
        app.typeKey(",", modifierFlags: .command)
        let buttons = SettingsUITestSupport.panes.map { app.toolbars.buttons[$0] }
        XCTAssertTrue(buttons[0].waitForExistence(timeout: 10))
        for (pane, button) in zip(SettingsUITestSupport.panes, buttons) {
            XCTAssertTrue(button.exists, pane)
        }
        let lefts = buttons.map(\.frame.minX)
        XCTAssertEqual(lefts, lefts.sorted(), "\(SettingsUITestSupport.panes)")
    }

    // Status, version and the Details osmatesd gave; Unregister… asks, and Cancel leaves it running.
    @MainActor
    func testGeneralShowsTheServiceAndAsksBeforeUnregistering() throws {
        app = UITestSupport.launch()
        SettingsUITestSupport.open("General", in: app)
        XCTAssertTrue(app.staticTexts["Running"].waitForExistence(timeout: 10))
        let version = element("settings.service.version")
        XCTAssertTrue(version.waitForExistence(timeout: 10))
        XCTAssertFalse(UITestSupport.text(of: version).isEmpty)

        SettingsUITestSupport.click("settings.service.details", in: app)
        let process = element("settings.service.process")
        XCTAssertTrue(process.waitForExistence(timeout: 5))
        let pid = UITestSupport.text(of: process)
        XCTAssertTrue(try UITestSupport.osmates("status").contains("pid \(pid),"), pid)
        XCTAssertTrue(element("settings.service.networks").exists)

        SettingsUITestSupport.click("settings.service.unregister", in: app)
        XCTAssertTrue(
            app.sheets.staticTexts.containing(UITestSupport.texts("==", "Unregister the background service?"))
                .firstMatch.waitForExistence(timeout: 5))
        SettingsUITestSupport.confirm("Cancel", in: app)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !self.app.sheets.firstMatch.exists })
        XCTAssertTrue(app.staticTexts["Running"].exists)
        XCTAssertTrue(try UITestSupport.osmates("status").contains("pid \(pid),"), "osmatesd still runs")
    }

    @MainActor
    func testGeneralPassesTheAccessibilityAudit() throws {
        app = UITestSupport.launch()
        let window = SettingsUITestSupport.open("General", in: app)
        XCTAssertTrue(element("settings.menuBarExtra").waitForExistence(timeout: 10))
        try UITestSupport.audit(app, window: window)
    }

    // The Apps list in a home of the test's own, so no app of the person's is read.
    @MainActor
    private func launchWithClientHome() throws {
        let home = FileManager.default.temporaryDirectory.appending(
            path: "osmates-settings-\(UUID().uuidString)", directoryHint: .isDirectory
        ).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        self.home = home
        app = UITestSupport.application()
        app.launchArguments += ["-TestClientHome", home.path(percentEncoded: false)]
        app.launch()
    }

    @MainActor
    func testAgentsHoldsTheApps() throws {
        try launchWithClientHome()

        let window = SettingsUITestSupport.open("Agents", in: app)

        let apps = element("agents.apps")
        XCTAssertTrue(apps.waitForExistence(timeout: 10))
        XCTAssertTrue(apps.staticTexts["On This Mac"].exists || apps.staticTexts["Not Found"].exists)
        XCTAssertFalse(element("settings.menuBarExtra").exists, "General's switches are not on Agents")
        try UITestSupport.audit(app, window: window)
    }

    // The library's search filters its own Apps, never the Agents tab, which has no search field.
    @MainActor
    func testTheLibrarySearchLeavesAgentsAlone() throws {
        try launchWithClientHome()
        let row = UITestSupport.sidebarRow("apps", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 30))
        row.click()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.click()
        search.typeText("zzz-no-such-app")
        let noResults = UITestSupport.texts("BEGINSWITH", "No Results")
        XCTAssertTrue(app.staticTexts.matching(noResults).firstMatch.waitForExistence(timeout: 5))

        let window = SettingsUITestSupport.open("Agents", in: app)

        XCTAssertTrue(window.descendants(matching: .any)["agents.apps"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(window.staticTexts.matching(noResults).firstMatch.exists)
        XCTAssertEqual(search.value as? String, "zzz-no-such-app", "the library keeps its search")
    }
}
