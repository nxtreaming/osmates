import XCTest

// The `make uitest` build has no Sparkle key, so it never checks for updates (ADR-0083). With TestBetaFolder its
// osmates.com, token and browser are a folder, so nothing reaches the keychain or the network, and the Debug app is a
// beta: Updates shows the connection in place of Include beta versions (ADR-0154).
final class UpdatesUITests: UITestCase {
    private var app: XCUIApplication!
    private var folder: URL?

    override func tearDown() async throws {
        await app?.terminate()
        if let folder {
            try? FileManager.default.removeItem(at: folder)
        }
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
        XCTAssertFalse(element("settings.updates.beta").exists, "a build of another channel has no beta connection")
    }

    @MainActor
    func testBetaUpdatesShowTheConnection() throws {
        let folder = try betaFolder(me: "rules", token: true)
        launch(beta: folder)
        XCTAssertTrue(status(is: "Connected as tester"))
        XCTAssertEqual(
            UITestSupport.text(of: element("settings.updates.beta.access")),
            "Accept the rules in the OSMates Discord server to get beta updates.")
        XCTAssertFalse(element("settings.updates.betaVersions").exists, "a beta gets betas through its connection")
        try UITestSupport.audit(app, window: SettingsUITestSupport.window(of: app))

        for (access, line) in [
            ("ended", "Your beta access ended."), ("unavailable", "Can’t check your beta access right now."),
        ] {
            try me(access, in: folder)
            reopenUpdates()
            XCTAssertTrue(
                UITestSupport.waitUntil(timeout: 10) {
                    UITestSupport.text(of: self.element("settings.updates.beta.access")) == line
                }, access)
        }
        try me("active", in: folder)
        reopenUpdates()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { !self.element("settings.updates.beta.access").exists })

        SettingsUITestSupport.click("settings.updates.beta.disconnect", in: app)
        SettingsUITestSupport.confirm("Disconnect", in: app)
        XCTAssertTrue(element("settings.updates.beta.connect").waitForExistence(timeout: 10))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appending(path: "token").path))
        XCTAssertEqual(try String(contentsOf: folder.appending(path: "forgotten"), encoding: .utf8), "forgotten\n")

        SettingsUITestSupport.click("settings.updates.beta.connect", in: app)
        XCTAssertTrue(status(is: "Connected as tester"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appending(path: "token").path))
    }

    // Disconnect… asks first; Cancel keeps the Mac connected.
    @MainActor
    func testDisconnectAsksFirst() throws {
        let folder = try betaFolder(me: "active", token: true)
        launch(beta: folder)
        XCTAssertTrue(status(is: "Connected as tester"))

        SettingsUITestSupport.click("settings.updates.beta.disconnect", in: app)
        XCTAssertTrue(
            app.sheets.staticTexts.containing(UITestSupport.texts("==", "Disconnect beta updates?")).firstMatch
                .waitForExistence(timeout: 5))
        SettingsUITestSupport.confirm("Cancel", in: app)

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !self.app.sheets.firstMatch.exists })
        XCTAssertTrue(element("settings.updates.beta.disconnect").exists)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appending(path: "token").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appending(path: "forgotten").path))
    }

    // A token the site no longer knows (401) is forgotten here too, and Connect shows.
    @MainActor
    func testBetaUpdatesOfAForgottenMacOfferConnect() throws {
        let folder = try betaFolder(me: nil, token: true)
        launch(beta: folder)
        XCTAssertTrue(element("settings.updates.beta.connect").waitForExistence(timeout: 10))
        XCTAssertTrue(status(is: "Beta updates come to a Mac connected with your Discord account."))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appending(path: "token").path))
    }

    // osmates.com's refusal shows under the connection; a cancelled page shows nothing.
    @MainActor
    func testBetaUpdatesSayWhyALinkFailed() throws {
        let folder = try betaFolder(me: nil, token: false)
        launch(beta: folder, answer: "access_denied")
        XCTAssertTrue(element("settings.updates.beta.connect").waitForExistence(timeout: 10))
        SettingsUITestSupport.click("settings.updates.beta.connect", in: app)
        let failure = element("settings.updates.beta.failure")
        XCTAssertTrue(failure.waitForExistence(timeout: 10))
        // The Label is one element whose own text is its title.
        XCTAssertTrue(
            UITestSupport.text(of: failure).hasPrefix("This Discord account isn’t a beta tester"),
            UITestSupport.text(of: failure))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appending(path: "token").path))
        app.terminate()

        launch(beta: folder, answer: "cancel")
        let again = element("settings.updates.beta.connect")
        XCTAssertTrue(again.waitForExistence(timeout: 10))
        SettingsUITestSupport.click("settings.updates.beta.connect", in: app)
        XCTAssertTrue(again.waitForExistence(timeout: 10))
        XCTAssertFalse(element("settings.updates.beta.failure").exists)
    }

    // A folder with GET /beta/api/me's answer, or none for a 401, and the Mac's token or none.
    private func betaFolder(me access: String?, token: Bool) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "updates-beta-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.folder = folder
        if let access {
            try me(access, in: folder)
        }
        if token {
            try Data("dGVzdC10b2tlbi1vZi10aGUtdWktdGVzdHMtMDEyMzQ1Njc".utf8).write(to: folder.appending(path: "token"))
        }
        return folder
    }

    private func me(_ access: String, in folder: URL) throws {
        try Data(#"{"name":"tester","access":"\#(access)"}"#.utf8).write(to: folder.appending(path: "me.json"))
    }

    @MainActor
    private func launch(beta folder: URL, answer: String = "code") {
        app = UITestSupport.application()
        app.launchArguments += ["-TestBetaFolder", folder.path, "-TestBetaAnswer", answer]
        app.launch()
        SettingsUITestSupport.open("Updates", in: app)
        XCTAssertTrue(element("settings.updates.beta").waitForExistence(timeout: 10))
    }

    // The pane asks GET /beta/api/me each time it shows.
    @MainActor
    private func reopenUpdates() {
        app.toolbars.buttons["General"].click()
        app.toolbars.buttons["Updates"].click()
        XCTAssertTrue(element("settings.updates.beta").waitForExistence(timeout: 10))
    }

    @MainActor
    private func status(is text: String) -> Bool {
        UITestSupport.waitUntil(timeout: 10) {
            UITestSupport.text(of: self.element("settings.updates.beta.status")) == text
        }
    }

    // A toggle in a grouped form is a switch or a checkbox, depending on its style.
    @MainActor
    private func element(_ identifier: String) -> XCUIElement {
        SettingsUITestSupport.element(identifier, in: app)
    }
}
