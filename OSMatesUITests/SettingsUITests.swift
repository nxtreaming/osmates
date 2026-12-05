import XCTest

// The Settings window's sidebar in order, the pane it kept, its search, Back and Forward, General's background service
// and the Agents pane with the apps agents connect through (ADR-0141, ADR-0155, ADR-0217, ADR-0218).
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
    func testAKeptPaneThatIsGoneOpensGeneral() throws {
        app = UITestSupport.application()
        app.launchArguments += ["-SettingsPane", "license"]
        app.launch()
        XCTAssertTrue(app.buttons["toolbar.newMachine"].waitForExistence(timeout: 30))

        app.typeKey(",", modifierFlags: .command)

        XCTAssertTrue(SettingsUITestSupport.row("Privacy", in: app).waitForExistence(timeout: 10))
        XCTAssertFalse(SettingsUITestSupport.row("License", in: app).exists)
        XCTAssertTrue(element("settings.menuBarExtra").waitForExistence(timeout: 5))
    }

    @MainActor
    func testThePanesAreInOrder() throws {
        app = UITestSupport.launch()
        app.typeKey(",", modifierFlags: .command)
        let rows = SettingsUITestSupport.panes.map { SettingsUITestSupport.row($0, in: app) }
        XCTAssertTrue(rows[0].waitForExistence(timeout: 10))
        for (pane, row) in zip(SettingsUITestSupport.panes, rows) {
            XCTAssertTrue(row.exists, pane)
        }
        let tops = rows.map(\.frame.minY)
        XCTAssertEqual(tops, tops.sorted(), "\(SettingsUITestSupport.panes)")
    }

    // Typing lists what matches under its pane; choosing a result opens its pane at it, and Escape brings the panes
    // back with that pane selected.
    @MainActor
    func testSearchFindsASettingAndOpensItsPane() throws {
        app = UITestSupport.launch()
        let window = SettingsUITestSupport.open("General", in: app)
        let field = window.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.click()
        field.typeText("time machine")
        let result = element("settings.result.backUpMachines")
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        XCTAssertFalse(SettingsUITestSupport.row("Remote", in: app).exists, "results replace the panes")

        result.click()
        XCTAssertTrue(element("settings.backUpMachines").waitForExistence(timeout: 5))
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { window.title == "Storage" }, window.title)

        field.click()
        field.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(SettingsUITestSupport.row("Remote", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(element("settings.backUpMachines").exists, "Storage stays")
    }

    @MainActor
    func testReturnInTheFieldOpensTheFirstResult() throws {
        app = UITestSupport.launch()
        let window = SettingsUITestSupport.open("General", in: app)
        let field = window.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.click()
        field.typeText("token\r")
        XCTAssertTrue(element("settings.remote.newToken").waitForExistence(timeout: 5))
    }

    @MainActor
    func testNoResultsSaysSo() throws {
        app = UITestSupport.launch()
        let window = SettingsUITestSupport.open("General", in: app)
        let field = window.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.click()
        field.typeText("zzz")
        XCTAssertTrue(element("settings.noResults").waitForExistence(timeout: 5))
    }

    // ⌘F puts the focus in the field. The sidebar always shows: ⌃⌘S is the library's, and does nothing here.
    @MainActor
    func testFindFocusesTheSearchField() throws {
        app = UITestSupport.launch()
        let window = SettingsUITestSupport.open("General", in: app)
        app.typeKey("s", modifierFlags: [.command, .control])
        XCTAssertTrue(SettingsUITestSupport.row("Privacy", in: app).isHittable)

        app.typeKey("f", modifierFlags: .command)
        app.typeText("ssh")
        XCTAssertTrue(element("settings.result.sshByName").waitForExistence(timeout: 5))
        XCTAssertEqual(window.searchFields.firstMatch.value as? String, "ssh")
    }

    // Two panes after General, then the toolbar's Back, ⌘[ and View > Forward walk the history.
    @MainActor
    func testBackAndForwardWalkThePanesShown() throws {
        app = UITestSupport.application()
        app.launchArguments += ["-SettingsPane", "general"]
        app.launch()
        XCTAssertTrue(app.buttons["toolbar.newMachine"].waitForExistence(timeout: 30))
        let window = SettingsUITestSupport.open("General", in: app)
        let back = element("settings.back")
        let forward = element("settings.forward")
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        SettingsUITestSupport.row("Storage", in: app).click()
        SettingsUITestSupport.row("Remote", in: app).click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { window.title == "Remote" }, window.title)
        XCTAssertFalse(forward.isEnabled)

        back.click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { window.title == "Storage" }, window.title)
        app.typeKey("[", modifierFlags: .command)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { window.title == "General" }, window.title)
        XCTAssertFalse(back.isEnabled)

        let view = app.menuBars.menuBarItems["View"]
        view.click()
        XCTAssertFalse(view.menuItems["Show Sidebar"].isEnabled)
        view.menuItems["Forward"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { window.title == "Storage" }, window.title)
        XCTAssertTrue(forward.isEnabled)
    }

    // Status, version and the Details osmatesd gave; Turn Off… asks, and Cancel leaves it running.
    @MainActor
    func testGeneralShowsTheServiceAndAsksBeforeTurningItOff() throws {
        app = UITestSupport.launch()
        SettingsUITestSupport.open("General", in: app)
        XCTAssertTrue(element("settings.service.status").waitForExistence(timeout: 10))
        XCTAssertEqual(UITestSupport.text(of: element("settings.service.status")), "On")
        let version = element("settings.service.version")
        XCTAssertTrue(version.waitForExistence(timeout: 10))
        XCTAssertFalse(UITestSupport.text(of: version).isEmpty)

        SettingsUITestSupport.click("settings.service.details", in: app)
        let process = element("settings.service.process")
        XCTAssertTrue(process.waitForExistence(timeout: 5))
        let pid = UITestSupport.text(of: process)
        XCTAssertTrue(try UITestSupport.osmates("status").contains("pid \(pid),"), pid)
        XCTAssertTrue(element("settings.service.networks").exists)

        SettingsUITestSupport.click("settings.service.turnOff", in: app)
        XCTAssertTrue(
            app.sheets.staticTexts.containing(UITestSupport.texts("==", "Turn off the background service?"))
                .firstMatch.waitForExistence(timeout: 5))
        SettingsUITestSupport.confirm("Cancel", in: app)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !self.app.sheets.firstMatch.exists })
        XCTAssertEqual(UITestSupport.text(of: element("settings.service.status")), "On")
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
}
