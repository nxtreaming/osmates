import XCTest

// A Debug helper dials with a second identity, so this Mac pairs with itself (ADR-0151 point 4). Both of the app's
// sheets live in Settings > Remote, one window that shows one sheet at a time, so `osmates remote pair` is the other
// Mac of each test. Escape closes either sheet once it says Done, and keeps the pairing.
final class PairingUITests: UITestCase {
    private static let helperDomain = "com.osmates.OSMates.Remote"
    private static let testIdentity = "OSMates device (UI test)"
    private static let testName = "OSMates UI test"
    private var app: XCUIApplication?
    private var other: RemoteUITestSupport.PairingCommand?
    private var turnedNetworkOn = false

    override func setUp() async throws {
        let status = try UITestSupport.osmates("remote", "status")
        try XCTSkipIf(status.contains("This Network is on"), "This Network is on")
        let paired = try RemoteUITestSupport.pairedNames()
        try XCTSkipIf(!(paired.paired + paired.reached).isEmpty, "a Mac is paired")
        restoresDefault(Self.helperDomain, "OSMATES_REMOTE_TEST_OUTGOING_IDENTITY")
        restoresDefault(Self.helperDomain, "OSMATES_REMOTE_TEST_OUTGOING_NAME")
        try Self.defaults("write", Self.helperDomain, "OSMATES_REMOTE_TEST_OUTGOING_IDENTITY", Self.testIdentity)
        try Self.defaults("write", Self.helperDomain, "OSMATES_REMOTE_TEST_OUTGOING_NAME", Self.testName)
        _ = try UITestSupport.osmates("remote", "set", "network", "on")
        turnedNetworkOn = true
    }

    override func tearDown() async throws {
        other?.end()
        _ = try? UITestSupport.osmates("remote", "unpair", Self.testName)
        if let reached = try? RemoteUITestSupport.pairedNames().reached.first {
            _ = try? UITestSupport.osmates("remote", "unpair", reached)
        }
        if turnedNetworkOn {
            _ = try? UITestSupport.osmates("remote", "set", "network", "off")
        }
        await app?.terminate()
    }

    private static func defaults(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/defaults")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
    }

    // Pair a Mac…: this Mac types the code the other shows, a wrong one first.
    @MainActor
    func testPairAMacTakesTheCodeTheOtherMacShows() throws {
        let app = UITestSupport.launch()
        self.app = app
        SettingsUITestSupport.open("Remote", in: app)
        let pair = SettingsUITestSupport.element("settings.remote.pair", in: app)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { pair.isEnabled })
        SettingsUITestSupport.click("settings.remote.pair", in: app)
        let waiting = SettingsUITestSupport.element("pairing.waiting", in: app)
        XCTAssertTrue(waiting.waitForExistence(timeout: 10))
        XCTAssertTrue(UITestSupport.text(of: waiting).contains("Connect to a Mac…"), UITestSupport.text(of: waiting))

        let other = try RemoteUITestSupport.PairingCommand(["remote", "pair", "--to", "127.0.0.1"])
        self.other = other
        let code = try XCTUnwrap(other.code(timeout: 30), other.text)
        let field = app.textFields["pairing.code"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.click()
        field.typeText(code == "000000" ? "111111" : "000000")
        app.buttons["pairing.submit"].firstMatch.click()
        XCTAssertTrue(SettingsUITestSupport.element("pairing.wrong", in: app).waitForExistence(timeout: 10))
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(code)
        app.buttons["pairing.submit"].firstMatch.click()
        XCTAssertTrue(SettingsUITestSupport.element("pairing.paired", in: app).waitForExistence(timeout: 10))

        XCTAssertTrue(other.waitFor("[y/N]", timeout: 10), other.text)
        other.send("y")
        XCTAssertTrue(other.waitFor("Paired with", timeout: 10), other.text)
        XCTAssertTrue(try RemoteUITestSupport.pairedNames().paired.contains(Self.testName))
        XCTAssertTrue(app.buttons["pairing.close"].firstMatch.exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { !SettingsUITestSupport.element("pairing.sheet", in: app).exists },
            "Escape closes it once it says Done")
        XCTAssertTrue(try RemoteUITestSupport.pairedNames().paired.contains(Self.testName), "the pairing stays")
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                SettingsUITestSupport.window(of: app).descendants(matching: .any)
                    .matching(UITestSupport.texts("BEGINSWITH", Self.testName)).firstMatch.exists
            }, "the pane lists the paired Mac")
    }

    // Connect to a Mac…: this Mac shows the code to type on the other, then keeps the pairing once the person says the
    // other Mac named it.
    @MainActor
    func testConnectToAMacShowsTheCodeToTypeThere() throws {
        let other = try RemoteUITestSupport.PairingCommand(["remote", "pair"])
        self.other = other
        XCTAssertTrue(other.waitFor("Pairing is open", timeout: 30), other.text)
        let app = UITestSupport.launch()
        self.app = app
        SettingsUITestSupport.open("Remote", in: app)
        SettingsUITestSupport.click("settings.remote.connect", in: app)
        let address = app.textFields["connect.address"].firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        address.click()
        address.typeText("127.0.0.1")
        app.buttons["connect.connect"].firstMatch.click()
        let shown = SettingsUITestSupport.element("connect.code", in: app)
        XCTAssertTrue(shown.waitForExistence(timeout: 30))
        let code = UITestSupport.text(of: shown)
        XCTAssertEqual(code.count, 6)

        other.send(code)
        XCTAssertTrue(other.waitFor("Paired with", timeout: 30), other.text)
        let keep = app.buttons["connect.keep"].firstMatch
        XCTAssertTrue(keep.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["connect.decline"].firstMatch.exists)
        keep.click()
        XCTAssertTrue(SettingsUITestSupport.element("connect.kept", in: app).waitForExistence(timeout: 10))
        let devices = try UITestSupport.osmates("remote", "devices")
        XCTAssertTrue(devices.contains("this Mac reaches it at 127.0.0.1"), devices)
        XCTAssertTrue(app.buttons["connect.close"].firstMatch.exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { !SettingsUITestSupport.element("connect.sheet", in: app).exists },
            "Escape closes it once it says Done")
        XCTAssertFalse(try RemoteUITestSupport.pairedNames().reached.isEmpty, "the pairing stays")
    }

    // Escape ends either sheet, and with it the pairing it began.
    @MainActor
    func testEscapeEndsAPairingThatHasBegun() throws {
        let app = UITestSupport.launch()
        self.app = app
        SettingsUITestSupport.open("Remote", in: app)
        let pair = SettingsUITestSupport.element("settings.remote.pair", in: app)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { pair.isEnabled })
        SettingsUITestSupport.click("settings.remote.pair", in: app)
        XCTAssertTrue(SettingsUITestSupport.element("pairing.waiting", in: app).waitForExistence(timeout: 10))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { !SettingsUITestSupport.element("pairing.sheet", in: app).exists })
        let joining = try RemoteUITestSupport.PairingCommand(["remote", "pair", "--to", "127.0.0.1"])
        self.other = joining
        XCTAssertNil(joining.code(timeout: 10), "no window is open to pair with: \(joining.text)")
        joining.end()

        let host = try RemoteUITestSupport.PairingCommand(["remote", "pair"])
        self.other = host
        XCTAssertTrue(host.waitFor("Pairing is open", timeout: 30), host.text)
        SettingsUITestSupport.click("settings.remote.connect", in: app)
        let address = app.textFields["connect.address"].firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        address.click()
        address.typeText("127.0.0.1")
        app.buttons["connect.connect"].firstMatch.click()
        let shown = SettingsUITestSupport.element("connect.code", in: app)
        XCTAssertTrue(shown.waitForExistence(timeout: 30))
        let code = UITestSupport.text(of: shown)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { host.codeAsks == 1 }, host.text)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { !SettingsUITestSupport.element("connect.sheet", in: app).exists })

        // This Mac's ask went with the sheet, so a code typed on the other Mac finds nobody asking. A wrong one, typed
        // before that Mac heard, costs only a try.
        let wrong = code == "000000" ? "111111" : "000000"
        for _ in 0..<3 where !host.text.contains("No Mac has connected yet") {
            let asks = host.codeAsks
            host.send(wrong)
            _ = UITestSupport.waitUntil(timeout: 10) {
                host.text.contains("No Mac has connected yet") || host.codeAsks > asks
            }
        }
        XCTAssertTrue(host.text.contains("No Mac has connected yet"), host.text)
    }
}
