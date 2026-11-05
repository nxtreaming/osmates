import Foundation
import OSMatesApplication
import OSMatesDomain
import XCTest

// Permissions: allowed ahead, edited and revoked with one editor and one request, what a creator may do shown, and a
// question answered from its row (ADR-0107 points 3 to 5).
final class AgentPermissionsUITests: UITestCase {
    private var app: XCUIApplication!
    private var made: [String] = []

    override func setUp() async throws {
        app = await UITestSupport.launch()
    }

    override func tearDown() async throws {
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

    // The runner's grants, as `osmates agents list --json` gives them.
    private func grants(on machine: String) throws -> [PermissionGrant] {
        let permissions = try JSONDecoder.iso8601.decode(
            AgentPermissions.self, from: Data(UITestSupport.osmates("agents", "list", "--json").utf8))
        let id = permissions.machineNames.first { $0.value == machine }?.key
        let runner = permissions.clients.filter { $0.client.executable == UITestSupport.runner }.map(\.client.key)
        return permissions.grants.filter { runner.contains($0.clientKey) && $0.target == id.map { .machine($0) } }
    }

    // The grant editor, not the Open panel's window or another sheet.
    @MainActor
    private func editor() -> XCUIElement {
        let sheet = app.descendants(matching: .any)["grant.sheet"].firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        return sheet
    }

    @MainActor
    func testAllowsAheadEditsAndRevokes() throws {
        let name = try machine()
        let window = UITestSupport.openAgents(app, section: "permissions")
        window.buttons["agents.permissions.allow"].click()
        var sheet = editor()
        sheet.buttons["grant.chooseProgram"].click()
        // The editor runs the Open panel as its own window, not as a second sheet.
        try UITestSupport.choose(URL(filePath: UITestSupport.runner), in: app)
        let target = sheet.popUpButtons["grant.target"]
        XCTAssertTrue(target.waitForExistence(timeout: 5))
        target.click()
        target.menuItems[name].click()
        sheet.checkBoxes["scope.observe"].click()
        try UITestSupport.audit(app)
        sheet.buttons["grant.save"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? self.grants(on: name))?.isEmpty == false })
        XCTAssertEqual(try grants(on: name).map(\.scopes), [[.observe]])
        XCTAssertEqual(try grants(on: name).first?.duration, .day, "the runner is signed ad hoc")

        let row = window.descendants(matching: .any)["agents.permissions.row"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        window.buttons["agents.permissions.edit"].click()
        sheet = editor()
        sheet.checkBoxes["scope.observe"].click()
        sheet.checkBoxes["scope.input"].click()
        sheet.buttons["grant.save"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? self.grants(on: name))?.map(\.scopes) == [[.input]] })

        row.click()
        window.buttons["agents.permissions.edit"].click()
        sheet = editor()
        sheet.checkBoxes["scope.input"].click()
        XCTAssertEqual(sheet.buttons["grant.save"].label, "Revoke")
        sheet.buttons["grant.save"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? self.grants(on: name))?.isEmpty == true })
    }

    // A clone the runner's client made through MCP shows what that gives it, without Edit or Revoke.
    @MainActor
    func testShowsWhatACreatorMay() throws {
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
        try UITestSupport.audit(app)
    }

    @MainActor
    func testAnswerBringsTheQuestionsSheet() throws {
        let name = try machine()
        let other = try machine()
        let session = try UITestSupport.mcpSession(on: name)
        defer { session.end() }
        _ = try session.start("vm_info", ["vm": other])
        let window = UITestSupport.openAgents(app, section: "permissions")
        let answer = window.buttons["agents.permissions.answer"].firstMatch
        XCTAssertTrue(answer.waitForExistence(timeout: 20))
        answer.click()
        XCTAssertTrue(app.descendants(matching: .any)["approval.sheet"].waitForExistence(timeout: 10))
        app.buttons["approval.deny"].click()
    }
}

extension JSONDecoder {
    static var iso8601: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
