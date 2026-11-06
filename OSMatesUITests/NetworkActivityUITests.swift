import OSMatesDomain
import XCTest

// SF-05's Network Access as a machine's window shows it, set in its Settings window: the network overlay, Restart and
// the Machine menu's items, checked against `osmates vm egress --json` (ADR-0086). Run by `make uitest`.
final class NetworkActivityUITests: UITestCase {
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
