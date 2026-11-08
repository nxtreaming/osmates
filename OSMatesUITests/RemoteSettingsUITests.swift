import XCTest

// Settings > Remote: This Mac, This Network, both ends of a pairing and the tokens. Runs only while Local and This
// Network are off, and puts back only what it changed (ADR-0150, ADR-0151, ADR-0155).
final class RemoteSettingsUITests: UITestCase {
    private var app: XCUIApplication?
    private var tokenID: String?
    private var turnedLocalOn = false
    private var turnedNetworkOn = false

    override func setUp() async throws {
        let status = try UITestSupport.osmates("remote", "status")
        try XCTSkipIf(status.hasPrefix("Local is on"), "Local is on")
        try XCTSkipIf(status.contains("This Network is on"), "This Network is on")
    }

    override func tearDown() async throws {
        if let tokenID {
            _ = try? UITestSupport.osmates("remote", "token", "revoke", tokenID)
        }
        if turnedLocalOn {
            _ = try? UITestSupport.osmates("remote", "set", "local", "off")
        }
        if turnedNetworkOn {
            _ = try? UITestSupport.osmates("remote", "set", "network", "off")
        }
        await app?.terminate()
    }

    // The id of the token the person named so, from `osmates remote tokens --json`.
    private static func tokenID(named name: String) throws -> String? {
        let listed = try UITestSupport.osmates("remote", "tokens", "--json")
        let tokens = try JSONSerialization.jsonObject(with: Data(listed.utf8)) as? [[String: Any]]
        return tokens?.first { $0["name"] as? String == name }?["id"] as? String
    }

    @MainActor
    func testLocalAndATokenThatShowsOnce() throws {
        let app = UITestSupport.launch()
        self.app = app
        let settings = SettingsUITestSupport.open("Remote", in: app)
        let toggle = app.descendants(matching: .any)["settings.remote.local"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? Int, 0, "off by default")

        UITestSupport.reveal(toggle, in: settings)
        turnedLocalOn = true
        toggle.click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 20) {
                (try? UITestSupport.osmates("remote", "status"))?.hasPrefix("Local is on") ?? false
            })
        XCTAssertEqual(
            UITestSupport.text(of: app.descendants(matching: .any)["settings.remote.url"].firstMatch),
            "http://127.0.0.1:7330/mcp")

        let name = UITestSupport.uniqueName("ui-token")
        SettingsUITestSupport.click("settings.remote.newToken", in: app)
        let field = app.textFields["settings.remote.tokenName"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.click()
        field.typeText(name)
        app.buttons["settings.remote.makeToken"].firstMatch.click()
        let secret = app.descendants(matching: .any)["settings.remote.secret"].firstMatch
        XCTAssertTrue(secret.waitForExistence(timeout: 10))
        let id = try XCTUnwrap(Self.tokenID(named: name))
        tokenID = id
        XCTAssertTrue(UITestSupport.text(of: secret).hasPrefix("osm_"))
        let row = app.descendants(matching: .any)["settings.remote.token.\(id)"].firstMatch
        app.buttons["settings.remote.done"].firstMatch.click()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertEqual(
            row.staticTexts.matching(UITestSupport.texts("CONTAINS", "\u{00B7}")).count, 0, "one fact a line")

        let revoke = app.buttons["settings.remote.revoke.\(id)"].firstMatch
        XCTAssertTrue(revoke.waitForExistence(timeout: 5))
        UITestSupport.reveal(revoke, in: settings)
        revoke.click()
        // In the confirmation's sheet: an unscoped query also finds the Touch Bar's copy, which takes no click.
        let confirm = app.sheets.buttons["Revoke"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                !((try? UITestSupport.osmates("remote", "tokens"))?.contains(name) ?? true)
            })
        tokenID = nil
    }

    // Escape closes New Token once the token shows, as Done does, and the token stays.
    @MainActor
    func testEscapeClosesNewTokenOnceItShows() throws {
        let app = UITestSupport.launch()
        self.app = app
        SettingsUITestSupport.open("Remote", in: app)
        let name = UITestSupport.uniqueName("ui-token")
        SettingsUITestSupport.click("settings.remote.newToken", in: app)
        let field = app.textFields["settings.remote.tokenName"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.click()
        field.typeText(name)
        app.buttons["settings.remote.makeToken"].firstMatch.click()
        XCTAssertTrue(
            app.descendants(matching: .any)["settings.remote.secret"].firstMatch.waitForExistence(timeout: 10))
        let id = try XCTUnwrap(Self.tokenID(named: name))
        tokenID = id

        app.typeKey(.escape, modifierFlags: [])
        let sheet = app.descendants(matching: .any)["settings.remote.tokenSheet"].firstMatch
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5), "Escape closes it once it says Done")
        XCTAssertEqual(try Self.tokenID(named: name), id, "the token stays")
        XCTAssertTrue(
            app.descendants(matching: .any)["settings.remote.token.\(id)"].firstMatch.waitForExistence(timeout: 5))
    }

    // This Network shows that it listens on port 7331 and this Mac's key once osmates-remoted reports it.
    @MainActor
    func testTurningOnEachPartShowsItsState() throws {
        let app = UITestSupport.launch()
        self.app = app
        let settings = SettingsUITestSupport.open("Remote", in: app)
        let toggle = app.descendants(matching: .any)["settings.remote.network"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? Int, 0, "off by default")
        XCTAssertFalse(app.buttons["settings.remote.pair"].firstMatch.isEnabled, "Pair a Mac… waits for This Network")
        XCTAssertTrue(app.buttons["settings.remote.connect"].firstMatch.isEnabled, "Connect to a Mac… does not")

        UITestSupport.reveal(toggle, in: settings)
        turnedNetworkOn = true
        toggle.click()
        let state = app.descendants(matching: .any)["settings.remote.networkState"].firstMatch
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 30) { UITestSupport.text(of: state).hasPrefix("Listening on port 7331") },
            UITestSupport.text(of: state))
        let fingerprint = app.descendants(matching: .any)["settings.remote.fingerprint"].firstMatch
        XCTAssertTrue(fingerprint.waitForExistence(timeout: 10))
        XCTAssertEqual(UITestSupport.text(of: fingerprint).count, 19, "four groups of four")
        XCTAssertTrue(app.buttons["settings.remote.pair"].firstMatch.isEnabled)

        toggle.click()
        turnedNetworkOn = false
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 20) {
                (try? UITestSupport.osmates("remote", "status"))?.contains("This Network is off") ?? false
            })
    }

    // Connect to a Mac… left the File menu for this pane; the pairing help says which Mac does what (inv-c).
    @MainActor
    func testConnectToAMacIsInRemote() throws {
        let app = UITestSupport.launch()
        self.app = app
        XCTAssertTrue(UITestSupport.library(of: app).waitForExistence(timeout: 30))
        app.menuBars.menuBarItems["File"].click()
        XCTAssertFalse(app.menuItems["Connect to Mac…"].exists)
        app.typeKey(.escape, modifierFlags: [])

        let settings = SettingsUITestSupport.open("Remote", in: app)
        let help = app.descendants(matching: .any)["settings.remote.pairingHelp"].firstMatch
        XCTAssertTrue(help.waitForExistence(timeout: 10))
        let words = UITestSupport.text(of: help)
        XCTAssertTrue(words.contains("Connect to a Mac…") && words.contains("type here the code it shows"), words)
        try UITestSupport.audit(app, window: settings)
        SettingsUITestSupport.click("settings.remote.connect", in: app)
        XCTAssertTrue(app.textFields["connect.address"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["connect.connect"].firstMatch.isEnabled, "nothing chosen or typed yet")
        app.buttons["connect.close"].firstMatch.click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { !app.descendants(matching: .any)["connect.sheet"].firstMatch.exists }
        )
    }
}
