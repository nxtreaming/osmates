import OSMatesDomain
import XCTest

// SF-05's Network Access section, alert and footers in a machine's Settings window, checked against `osmates vm egress
// --json` (ADR-0086). Run by `make uitest`.
final class NetworkAccessUITests: UITestCase {
    private var app: XCUIApplication!
    private var made: [String] = []

    override func setUp() async throws {
        app = await UITestSupport.launch()
    }

    override func tearDown() async throws {
        for name in made {
            UITestSupport.remove(name)
        }
        await app?.terminate()
    }

    @MainActor
    private func networkPane(running: Bool) throws -> (name: String, window: XCUIElement) {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.createMachine(name)
        if running {
            try UITestSupport.osmates("vm", "start", name, "--wait", "agent")
        }
        let row = app.row(name)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        app.menuBars.menuBarItems["Machine"].click()
        app.menuItems["Machine Settings…"].click()
        let window = UITestSupport.machineSettingsWindow(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        window.pane("Network").click()
        XCTAssertTrue(window.radioButtons["Allowed Destinations Only"].waitForExistence(timeout: 10))
        return (name, window)
    }

    // The section sits below the network's own, so each control is scrolled into view before it is used.
    @MainActor
    private func click(_ element: XCUIElement, in window: XCUIElement) {
        UITestSupport.reveal(element, in: window)
        element.click()
    }

    @MainActor
    private func egress(of name: String) throws -> EgressStatus {
        try JSONDecoder().decode(
            EgressStatus.self, from: Data(UITestSupport.osmates("vm", "egress", name, "--json").utf8))
    }

    @MainActor
    func testAStoppedMachineTakesAnAllowlistAndItsRules() throws {
        let (name, window) = try networkPane(running: false)
        click(window.radioButtons["Allowed Destinations Only"], in: window)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? self.egress(of: name))?.policy.mode == .allowlist })
        XCTAssertTrue(window.staticTexts["Takes effect when \(name) starts."].waitForExistence(timeout: 5))
        click(window.buttons["Add Destination"], in: window)
        let field = app.textFields["settings.egress.destination"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("example.com")
        app.buttons["Add"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? self.egress(of: name))?.policy.rules.map(\.description) == ["example.com"]
            })
        // macOS 27 shows the rules' List as an outline.
        let rule = window.outlines["settings.egress.rules"].outlineRows.containing(
            UITestSupport.texts("==", "example.com")
        ).firstMatch
        XCTAssertTrue(rule.waitForExistence(timeout: 5), "example.com's row")
        click(rule, in: window)
        click(window.buttons["Remove Destination"], in: window)
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? self.egress(of: name))?.policy.rules.isEmpty == true })
    }

    @MainActor
    func testAnAllowlistOnARunningMachineAsksAndRestartLaterTurnsTheNetworkOff() throws {
        let (name, window) = try networkPane(running: true)
        click(window.radioButtons["Allowed Destinations Only"], in: window)
        XCTAssertTrue(app.staticTexts["Restart “\(name)” to limit its network?"].waitForExistence(timeout: 5))
        app.buttons["Restart Later"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? self.egress(of: name))?.restartNeeded == true })
        let machineWindow = app.windows[name]
        XCTAssertTrue(
            machineWindow.staticTexts["Network off until you choose Machine > Restart"].waitForExistence(timeout: 10))
        app.menuBars.menuBarItems["Machine"].click()
        app.menuItems["Restart"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 180) { (try? self.egress(of: name))?.run == .filtered })
    }

    @MainActor
    func testBlockedAsksNothingAndOpenOnAFilteredRunOffersARestart() throws {
        let (name, window) = try networkPane(running: true)
        click(window.radioButtons["Blocked"], in: window)
        XCTAssertFalse(app.staticTexts["Restart “\(name)” to limit its network?"].waitForExistence(timeout: 2))
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? self.egress(of: name))?.policy.mode == .blocked })
        try UITestSupport.osmates("vm", "restart", name)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 180) { (try? self.egress(of: name))?.run == .filtered })
        click(window.radioButtons["Open"], in: window)
        XCTAssertTrue(
            window.staticTexts["\(name) gets its full speed back when it restarts."].waitForExistence(timeout: 10))
        XCTAssertTrue(window.buttons["Restart \(name)"].exists)
    }

    @MainActor
    func testTheMachineMenusRadioItemsFollowThePane() throws {
        let (name, window) = try networkPane(running: true)
        click(window.radioButtons["Blocked"], in: window)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? self.egress(of: name))?.policy.mode == .blocked })
        app.windows[name].click()
        app.menuBars.menuBarItems["Machine"].click()
        app.menuItems["Network Access"].hover()
        XCTAssertEqual(app.menuItems["Blocked"].value as? String, "selected")
        XCTAssertTrue(app.menuItems["Show Network Activity"].exists)
        XCTAssertTrue(app.menuItems["Restart"].exists)
    }
}
