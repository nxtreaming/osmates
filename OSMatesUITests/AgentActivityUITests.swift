import Foundation
import XCTest

// Activity: an agent's calls shown live with their outcomes and filters, a deleted machine still chosen, the trail
// verified, and an idle open section that costs osmatesd nothing (ADR-0107 points 7 and 9).
final class AgentActivityUITests: XCTestCase {
    private var app: XCUIApplication!
    private var made: [String] = []

    override func setUp() async throws {
        continueAfterFailure = false
        app = await UITestSupport.launch()
    }

    override func tearDown() async throws {
        for name in made.reversed() {
            UITestSupport.remove(name)
        }
        await app?.terminate()
    }

    @MainActor
    private func machine(display: Bool = false) throws -> String {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.createMachine(name, display: display)
        return name
    }

    @MainActor
    private func table() -> XCUIElement {
        let table = app.tables["agents.activity.table"]
        XCTAssertTrue(table.waitForExistence(timeout: 20))
        return table
    }

    @MainActor
    func testShowsAnAgentsCallsLive() throws {
        let name = try machine(display: true)
        let other = try machine()
        try UITestSupport.osmates("vm", "start", name)
        let window = UITestSupport.openAgents(app, section: "activity")
        let table = table()
        let session = try UITestSupport.mcpSession(on: name)
        defer { session.end() }
        try session.call("screen_capture", ["vm": name])
        let start = Date.now
        try session.call("input_actions", ["vm": name, "actions": [["action": "mouse_move", "x": 10, "y": 10]]])
        let row = table.cells.containing(NSPredicate(format: "value == %@", "input_actions")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 3), "the tail shows the call within 3 seconds")
        XCTAssertLessThan(Date.now.timeIntervalSince(start), 3.5)

        // Settings, narrower than the Agents window, takes the key window and leaves the table showing.
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.toolbars.buttons["General"].waitForExistence(timeout: 10))
        try session.call("input_actions", ["vm": name, "actions": [["action": "mouse_move", "x": 20, "y": 20]]])
        let calls = table.cells.containing(NSPredicate(format: "value == %@", "input_actions"))
        XCTAssertTrue(
            calls.element(boundBy: 1).waitForExistence(timeout: 3), "the tail runs on with another window in front")
        app.typeKey("w", modifierFlags: .command)

        _ = try session.start("vm_info", ["vm": other])
        window.checkBoxes["agents.activity.problems"].click()
        XCTAssertTrue(table.staticTexts["Asked"].waitForExistence(timeout: 10))
        window.checkBoxes["agents.activity.problems"].click()

        let otherRow = table.cells.containing(NSPredicate(format: "value == %@", other)).firstMatch
        XCTAssertTrue(otherRow.waitForExistence(timeout: 10))
        window.menuButtons["agents.activity.machine"].click()
        app.menuItems[name].click()
        XCTAssertTrue(otherRow.waitForNonExistence(timeout: 5), "the other machine's call goes")
        XCTAssertTrue(row.exists, "the machine's own call stays")

        let person = table.cells.containing(NSPredicate(format: "value == %@", "You, on the command line")).firstMatch
        XCTAssertTrue(person.waitForExistence(timeout: 10), "vm start, which the person typed")
        let from = window.menuButtons["agents.activity.from"]
        from.click()
        from.menuItems["Agents"].click()
        XCTAssertTrue(person.waitForNonExistence(timeout: 5), "the person's call goes")
        XCTAssertTrue(row.exists, "the agent's call stays")
        let search = window.searchFields.firstMatch
        search.click()
        search.typeText("input_actions")
        row.click()
        XCTAssertTrue(
            app.descendants(matching: .any)["agents.activity.inspector"].staticTexts["JSON-RPC ID"].waitForExistence(
                timeout: 5))
        try app.performAccessibilityAudit()
    }

    @MainActor
    func testKeepsADeletedMachine() throws {
        let name = try machine()
        try UITestSupport.osmates("vm", "info", name)
        UITestSupport.remove(name)
        made.removeAll { $0 == name }
        let window = UITestSupport.openAgents(app, section: "activity")
        _ = table()
        window.menuButtons["agents.activity.machine"].click()
        XCTAssertTrue(app.menuItems["\(name) (deleted)"].waitForExistence(timeout: 10))
        app.menuItems["Other Machine…"].click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        XCTAssertTrue(sheet.staticTexts[name].waitForExistence(timeout: 20))
        try app.performAccessibilityAudit()
        sheet.buttons["Cancel"].click()
    }

    @MainActor
    func testVerifiesTheTrail() throws {
        let window = UITestSupport.openAgents(app, section: "activity")
        window.buttons["agents.activity.verify"].click()
        XCTAssertTrue(app.descendants(matching: .any)["agents.verify.noProblem"].waitForExistence(timeout: 120))
        try app.performAccessibilityAudit()
        app.sheets.firstMatch.buttons["Done"].click()
    }

    // Open and idle for a minute, the tail's waiting pages cost osmatesd under 1% of a core.
    @MainActor
    func testStaysQuietWhileOpen() throws {
        _ = UITestSupport.openAgents(app, section: "activity")
        _ = table()
        Thread.sleep(forTimeInterval: 5)
        let before = try UITestSupport.daemonCPUTime()
        Thread.sleep(forTimeInterval: 60)
        let used = try UITestSupport.daemonCPUTime() - before
        XCTAssertLessThan(used, 0.6, "osmatesd used \(used) s of CPU in 60 s")
    }
}
