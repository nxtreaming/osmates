import Foundation
import OSMatesApplication
import OSMatesDomain
import XCTest

// Permissions: allowed ahead, edited and revoked with one editor that sends what changed, a program allowed by its path
// before it asks, the agent's actions from any row, a creator row's link to its source, the Machine picker and the
// Access Limit the inspector changes (ADR-0107 points 3 to 5, ADR-0155 point 11).
final class AgentPermissionsUITests: UITestCase {
    private var app: XCUIApplication!
    private var made: [String] = []

    override func setUp() async throws {
        app = await UITestSupport.launch()
    }

    override func tearDown() async throws {
        _ = try? UITestSupport.osmates("agents", "profile", UITestSupport.runner, "full")
        _ = try? UITestSupport.osmates("agents", "revoke", UITestSupport.runner)
        for name in made.reversed() {
            UITestSupport.remove(name)
        }
        await app?.terminate()
    }

    @MainActor
    private func machine() throws -> String {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.createMachine(name)
        return name
    }

    // The grant editor, not the Open panel's window or another sheet.
    @MainActor
    private func editor() -> XCUIElement {
        let sheet = app.descendants(matching: .any)["grant.sheet"].firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        return sheet
    }

    @MainActor
    private func row(in window: XCUIElement) -> XCUIElement {
        let row = window.descendants(matching: .any)["agents.permissions.row"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        return row
    }

    // The Agent pop-up lists known agents, so the runner must already have contacted OSMates.
    @MainActor
    func testAllowsAheadEditsAndRevokes() throws {
        let name = try machine()
        let other = try machine()
        try UITestSupport.osmates(
            "agents", "allow", UITestSupport.runner, "--vm", other, "--scope", "observe", "--for", "24h")
        let runner = try XCTUnwrap(UITestSupport.runnerClient())
        let window = UITestSupport.openAgents(app, section: "permissions")
        window.buttons["agents.permissions.allow"].click()
        var sheet = editor()
        UITestSupport.choose(containing: runner.name, in: sheet.popUpButtons["grant.client"])
        UITestSupport.choose(containing: name, in: sheet.popUpButtons["grant.target"])
        sheet.checkBoxes["scope.observe"].click()
        try UITestSupport.audit(app)
        // Return must not grant access by accident.
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(sheet.exists)
        XCTAssertTrue(try UITestSupport.runnerGrants(on: name).isEmpty)
        sheet.buttons["grant.save"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? UITestSupport.runnerGrants(on: name))?.isEmpty == false })
        XCTAssertEqual(try UITestSupport.runnerGrants(on: name).map(\.scopes), [[.observe]])
        XCTAssertEqual(try UITestSupport.runnerGrants(on: name).first?.duration, .day, "the runner is signed ad hoc")

        let row = window.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "agents.permissions.row", name)
        ).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        window.buttons["agents.permissions.edit"].click()
        sheet = editor()
        sheet.checkBoxes["scope.observe"].click()
        sheet.checkBoxes["scope.input"].click()
        sheet.buttons["grant.save"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? UITestSupport.runnerGrants(on: name))?.map(\.scopes) == [[.input]]
            })
        XCTAssertEqual(try UITestSupport.runnerGrants(on: other).map(\.scopes), [[.observe]], "the other stays")

        row.click()
        window.buttons["agents.permissions.edit"].click()
        sheet = editor()
        sheet.checkBoxes["scope.input"].click()
        XCTAssertEqual(sheet.buttons["grant.save"].label, "Revoke")
        sheet.buttons["grant.save"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? UITestSupport.runnerGrants(on: name))?.isEmpty == true })
    }

    // A grant made on the command line shows while Permissions is open, without a click.
    @MainActor
    func testAGrantFromTheCommandLineShowsWhilePermissionsIsOpen() throws {
        let name = try machine()
        let window = UITestSupport.openAgents(app, section: "permissions")
        try UITestSupport.osmates(
            "agents", "allow", UITestSupport.runner, "--vm", name, "--scope", "observe", "--for", "24h")
        let row = window.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "agents.permissions.row", name)
        ).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
    }

    // A clone the runner's client made through MCP shows what that gives it, without Edit or Revoke; its link selects
    // the row it comes from, also once no grant is left there, and its menu has the agent's actions.
    @MainActor
    func testShowsWhatACreatorMayAndWhereItComesFrom() throws {
        let name = try machine()
        let clone = UITestSupport.uniqueName()
        made.append(clone)
        try UITestSupport.osmates("agents", "allow", UITestSupport.runner, "--new-machines", "--for", "24h")
        let session = try UITestSupport.mcpSession(on: name)
        defer { session.end() }
        try session.call("vm_clone", ["source": name, "name": clone])
        let window = UITestSupport.openAgents(app, section: "permissions")
        let creator = window.descendants(matching: .any)["agents.permissions.creator"].firstMatch
        XCTAssertTrue(creator.waitForExistence(timeout: 10))
        creator.click()
        XCTAssertFalse(window.buttons["agents.permissions.edit"].isEnabled)
        XCTAssertFalse(window.buttons["agents.permissions.revoke"].isEnabled)
        XCTAssertTrue(window.menuButtons["agents.permissions.agent"].isEnabled, "the agent's actions stay reachable")
        try UITestSupport.audit(app)

        creator.buttons["agents.permissions.source"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { window.buttons["agents.permissions.edit"].isEnabled })

        creator.rightClick()
        XCTAssertTrue(window.menuItems["agents.permissions.revokeEverything"].waitForExistence(timeout: 5))
        window.menuItems["agents.permissions.revokeEverything"].click()
        let revoke = app.buttons["Revoke Everything"].firstMatch
        XCTAssertTrue(revoke.waitForExistence(timeout: 5))
        revoke.click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? UITestSupport.runnerGrants(on: name))?.isEmpty == true })

        // With no grant left on the source, its row says so, the link still selects it, and it offers Allow….
        let source = window.descendants(matching: .any)["agents.permissions.unallowed"].firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 10))
        creator.click()
        creator.buttons["agents.permissions.source"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { window.buttons["agents.permissions.edit"].isEnabled })
        XCTAssertFalse(window.buttons["agents.permissions.revoke"].isEnabled, "nothing there to revoke")
        try UITestSupport.audit(app)
        source.buttons["agents.permissions.allowSource"].click()
        let sheet = editor()
        XCTAssertEqual(sheet.buttons["grant.save"].label, "Allow")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
    }

    // The toolbar's Machine picker keeps one machine's rows; another machine's row goes.
    @MainActor
    func testTheMachinePickerKeepsOneMachine() throws {
        let name = try machine()
        let other = try machine()
        for machine in [name, other] {
            try UITestSupport.osmates(
                "agents", "allow", UITestSupport.runner, "--vm", machine, "--scope", "observe", "--for", "24h")
        }
        let window = UITestSupport.openAgents(app, section: "permissions")
        let rows = { (machine: String) in
            window.descendants(matching: .any).matching(
                NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "agents.permissions.row", "“\(machine)”"))
        }
        XCTAssertTrue(rows(name).firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(rows(other).firstMatch.waitForExistence(timeout: 10))
        UITestSupport.choose(containing: name, in: window.popUpButtons["library.machineFilter"])
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { rows(other).count == 0 }, "the other machine's row goes")
        XCTAssertTrue(rows(name).firstMatch.exists, "the chosen machine's row stays")
    }

    // The Access Limit the command line set shows in the inspector's picker and on the agent's rows; the picker
    // changes it as `osmates agents profile` does (ADR-0143).
    @MainActor
    func testTheInspectorChangesTheAccessLimit() throws {
        let name = try machine()
        try UITestSupport.osmates(
            "agents", "allow", UITestSupport.runner, "--vm", name, "--scope", "observe", "--for", "24h")
        try UITestSupport.osmates("agents", "profile", UITestSupport.runner, "operator")
        let window = UITestSupport.openAgents(app, section: "permissions")
        let row = row(in: window)
        XCTAssertTrue(row.label.contains("Limited by Operator"), row.label)
        row.click()
        let limit = window.popUpButtons["agents.permissions.limit"]
        XCTAssertTrue(limit.waitForExistence(timeout: 10), "the inspector shows (⌃⌘I)")
        XCTAssertEqual(UITestSupport.chosen(in: limit), "Operator")

        UITestSupport.choose("Read Only", in: limit)
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? UITestSupport.agentPermissions())?.clients.first { $0.client.executable == UITestSupport.runner }?
                    .profile == .readOnly
            })
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { self.row(in: window).label.contains("Limited by Read Only") })
        UITestSupport.choose("Full", in: limit)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { !self.row(in: window).label.contains("Limited by") })
        try UITestSupport.audit(app, window: window)
    }

    // Choose Program… allows a program that has not asked yet by the path of its executable, which osmatesd reads the
    // signature of; it then shows as an agent with its grant (ADR-0077 point 2).
    @MainActor
    func testChooseProgramAllowsAProgramThatHasNotAsked() throws {
        let name = try machine()
        let program = URL(filePath: "/usr/bin/true")
        let window = UITestSupport.openAgents(app, section: "permissions")
        window.buttons["agents.permissions.allow"].click()
        let sheet = editor()
        let client = sheet.popUpButtons["grant.client"]
        UITestSupport.choose("Choose Program…", in: client)
        try UITestSupport.choose(program, in: app)
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 5) { UITestSupport.chosen(in: client).hasSuffix("/usr/bin/true") },
            UITestSupport.chosen(in: client))
        UITestSupport.choose(containing: name, in: sheet.popUpButtons["grant.target"])
        sheet.checkBoxes["scope.observe"].click()
        sheet.buttons["grant.save"].click()

        XCTAssertTrue(sheet.waitForNonExistence(timeout: 10), "Save closes the sheet")
        let permissions = try UITestSupport.agentPermissions()
        let allowed = try XCTUnwrap(permissions.clients.first { $0.client.executable == program.path })
        let machine = try XCTUnwrap(permissions.machineNames.first { $0.value == name }?.key)
        XCTAssertEqual(
            permissions.grants.filter { $0.clientKey == allowed.client.key && $0.target == .machine(machine) }
                .map(\.scopes),
            [[.observe]])
        try UITestSupport.osmates("agents", "revoke", program.path, "--vm", name)
    }
}

extension JSONDecoder {
    static var iso8601: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
