import OSMatesDomain
import XCTest

// The Network pane's Network Access in a machine's Settings window, checked against `osmates vm egress --json`
// (ADR-0086); the machine window's side is NetworkActivityUITests'. Run by `make uitest`.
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
        let window = try MachineSettingsUITestSupport.open("Network", of: name, running: running, in: app)
        XCTAssertTrue(window.radioButtons["Allowed Destinations Only"].waitForExistence(timeout: 10))
        return (name, window)
    }

    @MainActor
    private func click(_ element: XCUIElement, in window: XCUIElement) {
        MachineSettingsUITestSupport.click(element, in: window)
    }

    @MainActor
    private func rules(of name: String) -> [String]? {
        (try? MachineSettingsUITestSupport.egress(of: name))?.policy.rules.map(\.description)
    }

    // macOS 27 shows the rules' Table as an outline.
    @MainActor
    private func ruleRow(_ rule: String, in window: XCUIElement) -> XCUIElement {
        window.outlines["settings.egress.rules"].outlineRows.containing(UITestSupport.texts("==", rule)).firstMatch
    }

    // Add Destination takes trimmed text it can read and says why it can't (A-D16); Remove and the Delete key take
    // the selected rule.
    @MainActor
    func testAStoppedMachineTakesAnAllowlistAndItsRules() throws {
        let (name, window) = try networkPane(running: false)
        click(window.radioButtons["Allowed Destinations Only"], in: window)
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? MachineSettingsUITestSupport.egress(of: name))?.policy.mode == .allowlist
            })
        XCTAssertTrue(window.staticTexts["Takes effect when “\(name)” starts."].waitForExistence(timeout: 5))
        XCTAssertFalse(window.buttons["Remove Destination"].isEnabled, "nothing is selected")

        click(window.buttons["Add Destination"], in: window)
        let sheet = app.sheets.firstMatch
        let field = sheet.textFields["settings.egress.destination"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("   ")
        XCTAssertFalse(sheet.buttons["Add"].isEnabled, "spaces name no destination")
        XCTAssertFalse(sheet.descendants(matching: .any)["settings.egress.destinationProblem"].exists)
        field.typeText("example.com:99999")
        XCTAssertTrue(
            sheet.descendants(matching: .any)["settings.egress.destinationProblem"].waitForExistence(timeout: 5))
        XCTAssertFalse(sheet.buttons["Add"].isEnabled)
        field.typeKey("a", modifierFlags: .command)
        field.typeText("  example.com  ")
        XCTAssertTrue(sheet.buttons["Add"].isEnabled)
        sheet.buttons["Add"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.rules(of: name) == ["example.com"] })

        try UITestSupport.osmates("vm", "egress", name, "--allow", "10.0.0.0/8")
        XCTAssertTrue(ruleRow("10.0.0.0/8", in: window).waitForExistence(timeout: 10), "a rule added elsewhere shows")
        click(ruleRow("example.com", in: window), in: window)
        XCTAssertTrue(window.buttons["Remove Destination"].isEnabled)
        click(window.buttons["Remove Destination"], in: window)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.rules(of: name) == ["10.0.0.0/8"] })
        XCTAssertFalse(window.buttons["Remove Destination"].isEnabled, "the removed rule's selection went with it")

        click(ruleRow("10.0.0.0/8", in: window), in: window)
        window.typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.rules(of: name) == [] })
        try UITestSupport.audit(app, window: window)
    }

    // A preset is one switch, sent alone.
    @MainActor
    func testAPresetIsOneSwitch() throws {
        let (name, window) = try networkPane(running: false)
        click(window.radioButtons["Allowed Destinations Only"], in: window)
        let github = MachineSettingsUITestSupport.element("settings.egress.preset.github", in: window)
        XCTAssertTrue(github.waitForExistence(timeout: 10))
        click(github, in: window)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.rules(of: name) == ["preset:github"] })
        click(github, in: window)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.rules(of: name) == [] })
    }

    // Blocked turns the network off without a question; Open on a filtered run offers a restart for full speed.
    @MainActor
    func testBlockedAsksNothingAndOpenOnAFilteredRunOffersARestart() throws {
        let (name, window) = try networkPane(running: true)
        click(window.radioButtons["Blocked"], in: window)
        XCTAssertFalse(app.staticTexts["Restart “\(name)” to limit its network?"].waitForExistence(timeout: 2))
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? MachineSettingsUITestSupport.egress(of: name))?.policy.mode == .blocked
            })
        try UITestSupport.osmates("vm", "restart", name)
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 180) {
                (try? MachineSettingsUITestSupport.egress(of: name))?.run == .filtered
            })
        click(window.radioButtons["Open"], in: window)
        XCTAssertTrue(
            window.staticTexts["“\(name)” gets its full speed back when it restarts."].waitForExistence(timeout: 10))
        XCTAssertTrue(window.buttons["settings.egress.restart"].exists)
    }

    // The question takes the shared words; Cancel leaves the network as it was.
    @MainActor
    func testAnAllowlistOnARunningMachineAsksFirstAndCancelChangesNothing() throws {
        let (name, window) = try networkPane(running: true)
        click(window.radioButtons["Allowed Destinations Only"], in: window)
        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.staticTexts["Restart “\(name)” to limit its network?"].waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["Its network is off until OSMates restarts it. Programs in it quit."].exists)
        XCTAssertTrue(alert.buttons["Restart"].exists && alert.buttons["Restart Later"].exists)
        alert.buttons["Cancel"].click()
        XCTAssertEqual(try MachineSettingsUITestSupport.egress(of: name).policy.mode, .open)
        XCTAssertEqual(window.radioButtons["Open"].value as? Int, 1)
    }

    // No button of the question takes Return: programs in the machine quit (design 7.3). Audited while it asks; Escape
    // cancels.
    @MainActor
    func testReturnLeavesTheRestartQuestionUnanswered() throws {
        let (name, window) = try networkPane(running: true)
        click(window.radioButtons["Allowed Destinations Only"], in: window)
        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.staticTexts["Restart “\(name)” to limit its network?"].waitForExistence(timeout: 5))
        app.typeKey(.return, modifierFlags: [])
        XCTAssertFalse(alert.waitForNonExistence(timeout: 2), "Return answers nothing")
        XCTAssertEqual(try MachineSettingsUITestSupport.egress(of: name).policy.mode, .open)
        XCTAssertEqual(UITestSupport.status(of: name)?.state, .running)
        try UITestSupport.audit(app, window: window, surface: "Machine Settings' restart question")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        XCTAssertEqual(try MachineSettingsUITestSupport.egress(of: name).policy.mode, .open)
        XCTAssertEqual(UITestSupport.status(of: name)?.state, .running)
    }
}
