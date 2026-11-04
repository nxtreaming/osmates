import XCTest

// A Debug helper dials with a second identity, so the app pairs this Mac with itself (ADR-0151 point 4).
final class PairingUITests: XCTestCase {
    private static let helperDomain = "com.osmates.OSMates.Remote"
    private static let testIdentity = "OSMates device (UI test)"
    private static let testName = "OSMates UI test"
    private var app: XCUIApplication?
    private var turnedNetworkOn = false

    override func setUp() async throws {
        continueAfterFailure = false
        let status = try UITestSupport.osmates("remote", "status")
        try XCTSkipIf(status.contains("This Network is on"), "This Network is on")
        let listed = try UITestSupport.osmates("remote", "devices", "--json")
        let devices = try JSONSerialization.jsonObject(with: Data(listed.utf8)) as? [String: Any]
        let paired = (devices?["paired"] as? [Any] ?? []) + (devices?["reached"] as? [Any] ?? [])
        try XCTSkipIf(!paired.isEmpty, "a Mac is paired")
        try Self.defaults("write", Self.helperDomain, "OSMATES_REMOTE_TEST_OUTGOING_IDENTITY", Self.testIdentity)
        try Self.defaults("write", Self.helperDomain, "OSMATES_REMOTE_TEST_OUTGOING_NAME", Self.testName)
    }

    override func tearDown() async throws {
        _ = try? UITestSupport.osmates("remote", "unpair", Self.testName)
        if let reached = try? Self.reachedName() {
            _ = try? UITestSupport.osmates("remote", "unpair", reached)
        }
        if turnedNetworkOn {
            _ = try? UITestSupport.osmates("remote", "set", "network", "off")
        }
        try? Self.defaults("delete", Self.helperDomain, "OSMATES_REMOTE_TEST_OUTGOING_IDENTITY")
        try? Self.defaults("delete", Self.helperDomain, "OSMATES_REMOTE_TEST_OUTGOING_NAME")
        await app?.terminate()
    }

    private static func defaults(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/defaults")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
    }

    // The name this Mac keeps for itself as a Mac it reaches, from `osmates remote devices --json`.
    private static func reachedName() throws -> String? {
        let listed = try UITestSupport.osmates("remote", "devices", "--json")
        let devices = try JSONSerialization.jsonObject(with: Data(listed.utf8)) as? [String: Any]
        return (devices?["reached"] as? [[String: Any]])?.first?["name"] as? String
    }

    @MainActor
    func testTypedCodePairsTwoAppInstances() throws {
        _ = try UITestSupport.osmates("remote", "set", "network", "on")
        turnedNetworkOn = true
        let app = UITestSupport.launch()
        self.app = app

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.toolbars.buttons["Remote"].waitForExistence(timeout: 10))
        app.toolbars.buttons["Remote"].click()
        let pair = app.buttons["settings.remote.pair"].firstMatch
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { pair.isEnabled })
        pair.click()
        XCTAssertTrue(app.descendants(matching: .any)["pairing.waiting"].firstMatch.waitForExistence(timeout: 10))

        let library = app.windows["OSMates"].firstMatch
        library.click()
        app.menuBars.menuBarItems["File"].click()
        app.menuItems["Connect to Mac…"].click()
        let address = app.textFields["connect.address"].firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        address.click()
        address.typeText("127.0.0.1")
        app.buttons["connect.connect"].firstMatch.click()
        let shown = app.descendants(matching: .any)["connect.code"].firstMatch
        XCTAssertTrue(shown.waitForExistence(timeout: 30))
        let code = UITestSupport.text(of: shown)
        XCTAssertEqual(code.count, 6)

        let field = app.textFields["pairing.code"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.click()
        field.typeText("000000" == code ? "111111" : "000000")
        app.buttons["pairing.submit"].firstMatch.click()
        XCTAssertTrue(app.descendants(matching: .any)["pairing.wrong"].firstMatch.waitForExistence(timeout: 10))
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(code)
        app.buttons["pairing.submit"].firstMatch.click()
        XCTAssertTrue(app.descendants(matching: .any)["pairing.paired"].firstMatch.waitForExistence(timeout: 10))

        let keep = app.buttons["connect.keep"].firstMatch
        XCTAssertTrue(keep.waitForExistence(timeout: 10))
        keep.click()
        XCTAssertTrue(app.descendants(matching: .any)["connect.kept"].firstMatch.waitForExistence(timeout: 10))
        let devices = try UITestSupport.osmates("remote", "devices")
        XCTAssertTrue(devices.contains("\(Self.testName) ("), devices)
        XCTAssertTrue(devices.contains("this Mac reaches it at 127.0.0.1"), devices)
    }
}
