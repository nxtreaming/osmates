import Foundation
import OSMatesApplication
import OSMatesDomain
import XCTest

// Permissions and the Agent Question window (ADR-0155 point 11).
extension UITestSupport {
    // By the scene's identifier: its title is the question.
    @MainActor
    static func questionWindow(of app: XCUIApplication) -> XCUIElement {
        app.windows["agent-question"]
    }

    // What `osmates agents list --json` says the person sees.
    static func agentPermissions() throws -> AgentPermissions {
        try JSONDecoder.iso8601.decode(AgentPermissions.self, from: Data(osmates("agents", "list", "--json").utf8))
    }

    // The runner's client, which `osmates agents allow` names by its path.
    static func runnerClient() throws -> AgentClient? {
        try agentPermissions().clients.first { $0.client.executable == runner }?.client
    }

    // The runner's grants on a machine.
    static func runnerGrants(on machine: String) throws -> [PermissionGrant] {
        let permissions = try agentPermissions()
        let id = permissions.machineNames.first { $0.value == machine }?.key
        let runner = permissions.clients.filter { $0.client.executable == runner }.map(\.client.key)
        return permissions.grants.filter { runner.contains($0.clientKey) && $0.target == id.map { .machine($0) } }
    }

    static func openQuestions() throws -> [ApprovalRequest] {
        try agentPermissions().questions.filter { $0.state == .pending }
    }

    // A pop-up's item whose title has `text`, as the agent's display name quotes and qualifies its name.
    @MainActor
    static func choose(containing text: String, in popUp: XCUIElement) {
        popUp.click()
        let item = popUp.menuItems.matching(NSPredicate(format: "title CONTAINS %@", text)).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), "no item with \(text)")
        item.click()
    }

    // Pairs this Mac with itself, as PairingUITests does through a Debug helper that dials with a second identity
    // (ADR-0151 point 4); returns the name this Mac keeps for the Mac it reaches. The caller restores the helper's
    // defaults and unpairs.
    @MainActor
    static func pairWithItself(_ app: XCUIApplication) throws -> String {
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.toolbars.buttons["Remote"].waitForExistence(timeout: 10))
        app.toolbars.buttons["Remote"].click()
        let pair = app.buttons["settings.remote.pair"].firstMatch
        XCTAssertTrue(waitUntil(timeout: 30) { pair.isEnabled })
        pair.click()
        XCTAssertTrue(app.descendants(matching: .any)["pairing.waiting"].firstMatch.waitForExistence(timeout: 10))
        library(of: app).click()
        app.menuBars.menuBarItems["File"].click()
        app.menuItems["Connect to Mac…"].click()
        let address = app.textFields["connect.address"].firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        address.click()
        address.typeText("127.0.0.1")
        app.buttons["connect.connect"].firstMatch.click()
        let shown = app.descendants(matching: .any)["connect.code"].firstMatch
        XCTAssertTrue(shown.waitForExistence(timeout: 30))
        let field = app.textFields["pairing.code"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.click()
        field.typeText(text(of: shown))
        app.buttons["pairing.submit"].firstMatch.click()
        XCTAssertTrue(app.descendants(matching: .any)["pairing.paired"].firstMatch.waitForExistence(timeout: 10))
        let keep = app.buttons["connect.keep"].firstMatch
        XCTAssertTrue(keep.waitForExistence(timeout: 10))
        keep.click()
        XCTAssertTrue(app.descendants(matching: .any)["connect.kept"].firstMatch.waitForExistence(timeout: 10))
        app.typeKey("w", modifierFlags: .command)
        let listed = try osmates("remote", "devices", "--json")
        let devices = try JSONSerialization.jsonObject(with: Data(listed.utf8)) as? [String: Any]
        let reached = (devices?["reached"] as? [[String: Any]])?.first?["name"] as? String
        return try XCTUnwrap(reached, "this Mac reaches itself")
    }
}
