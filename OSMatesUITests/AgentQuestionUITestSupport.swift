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
    // (ADR-0151 point 4): `osmates remote pair` is the Mac this one reaches through Settings > Remote > Connect to a
    // Mac…; returns the name this Mac keeps for it. The caller restores the helper's defaults and unpairs. A failed
    // assertion stops the test past any defer, so the test's teardown ends the other Mac's command.
    @MainActor
    static func pairWithItself(_ app: XCUIApplication, in test: XCTestCase) throws -> String {
        let other = try RemoteUITestSupport.PairingCommand(["remote", "pair"])
        test.addTeardownBlock { @MainActor in other.end() }
        defer { other.end() }
        try require(other.waitFor("Pairing is open", timeout: 30), other.text)
        SettingsUITestSupport.open("Remote", in: app)
        SettingsUITestSupport.click("settings.remote.connect", in: app)
        let address = app.textFields["connect.address"].firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        address.click()
        address.typeText("127.0.0.1")
        app.buttons["connect.connect"].firstMatch.click()
        let shown = app.descendants(matching: .any)["connect.code"].firstMatch
        XCTAssertTrue(shown.waitForExistence(timeout: 30))
        other.send(text(of: shown))
        try require(other.waitFor("Paired with", timeout: 30), other.text)
        let keep = app.buttons["connect.keep"].firstMatch
        XCTAssertTrue(keep.waitForExistence(timeout: 10))
        keep.click()
        XCTAssertTrue(app.descendants(matching: .any)["connect.kept"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["connect.close"].firstMatch.click()
        app.typeKey("w", modifierFlags: .command)
        let reached = try RemoteUITestSupport.pairedNames().reached.first
        return try XCTUnwrap(reached, "this Mac reaches itself")
    }
}
