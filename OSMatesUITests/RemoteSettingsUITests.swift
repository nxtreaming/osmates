import XCTest

// Runs only while Local is off, and puts back only what it changed (ADR-0150).
final class RemoteSettingsUITests: XCTestCase {
    private var app: XCUIApplication?
    private var tokenID: String?
    private var turnedLocalOn = false

    override func setUp() async throws {
        continueAfterFailure = false
        let status = try UITestSupport.osmates("remote", "status")
        try XCTSkipIf(status.hasPrefix("Local is on"), "Local is on")
    }

    override func tearDown() async throws {
        if let tokenID {
            _ = try? UITestSupport.osmates("remote", "token", "revoke", tokenID)
        }
        if turnedLocalOn {
            _ = try? UITestSupport.osmates("remote", "set", "local", "off")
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
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.toolbars.buttons["Remote"].waitForExistence(timeout: 10))
        app.toolbars.buttons["Remote"].click()
        let toggle = app.descendants(matching: .any)["settings.remote.local"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? Int, 0, "off by default")
        let settings = app.windows.containing(.any, identifier: "settings.remote.local").firstMatch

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
        app.descendants(matching: .any)["settings.remote.newToken"].firstMatch.click()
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
        app.buttons["settings.remote.done"].firstMatch.click()

        let revoke = app.buttons["settings.remote.revoke.\(id)"].firstMatch
        XCTAssertTrue(revoke.waitForExistence(timeout: 5))
        UITestSupport.reveal(revoke, in: settings)
        revoke.click()
        app.buttons["Revoke"].firstMatch.click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                !((try? UITestSupport.osmates("remote", "tokens"))?.contains(name) ?? true)
            })
        tokenID = nil
    }
}
