import Foundation
import OSMatesPresentation
import XCTest

// Settings > Agents: Connect, Change and Disconnect write only OSMates' entry, in a home of the test's own, which
// `-TestClientHome` gives a Debug app; `claude` is looked for only in its .local/bin (ADR-0107 point 2, ADR-0155).
final class AgentAppsUITests: UITestCase {
    private var app: XCUIApplication!
    private var home: URL!

    override func setUp() async throws {
        let home = FileManager.default.temporaryDirectory.appending(
            path: "osmates-agent-apps-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home.appending(path: ".cursor"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appending(path: ".claude"), withIntermediateDirectories: true)
        self.home = home
        app = await Self.application(home: home)
    }

    @MainActor
    private static func application(home: URL) -> XCUIApplication {
        let app = UITestSupport.application()
        app.launchArguments += ["-TestClientHome", home.path(percentEncoded: false)]
        return app
    }

    override func tearDown() async throws {
        await app?.terminate()
        try? FileManager.default.removeItem(at: home)
    }

    private var helper: String {
        UITestSupport.cli.resolvingSymlinksInPath().path(percentEncoded: false)
    }

    private func cursorEntry() throws -> [String: Any]? {
        let file = home.appending(path: ".cursor/mcp.json")
        guard FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else { return nil }
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        return (json?["mcpServers"] as? [String: Any])?["osmates"] as? [String: Any]
    }

    @MainActor
    private func sheet() -> XCUIElement {
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        return sheet
    }

    @MainActor
    private func openAgents() -> XCUIElement {
        let window = SettingsUITestSupport.open("Agents", in: app)
        XCTAssertTrue(window.descendants(matching: .any)["agents.apps"].firstMatch.waitForExistence(timeout: 10))
        return window
    }

    // Read the file the change names, not the sheet's words: Return must not save a change of tools.
    @MainActor
    func testConnectsChangesAndDisconnectsAnApp() throws {
        app.launch()
        let window = openAgents()
        XCTAssertFalse(UITestSupport.sidebarRow("apps", in: app).exists, "Apps left the library")
        SettingsUITestSupport.click("agents.apps.cursor.connect", in: app)
        let connect = sheet()
        let adds = connect.descendants(matching: .any)["agents.connect.adds"].firstMatch
        XCTAssertTrue(adds.waitForExistence(timeout: 10))
        XCTAssertTrue(UITestSupport.text(of: adds).contains(helper), "the added lines name this build's osmates")
        try UITestSupport.audit(app, window: window)
        connect.buttons["agents.connect.apply"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? self.cursorEntry()) != nil })
        XCTAssertEqual(try cursorEntry()?["command"] as? String, helper)
        XCTAssertEqual(try cursorEntry()?["args"] as? [String], ["mcp"])
        let state = window.descendants(matching: .any)["agents.apps.cursor.state"].firstMatch
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { UITestSupport.text(of: state) == "Connected with Full tools" },
            UITestSupport.text(of: state))

        SettingsUITestSupport.click("agents.apps.cursor.connect", in: app)
        let change = sheet()
        change.radioButtons["Read Only"].click()
        let removes = change.descendants(matching: .any)["agents.connect.removes"].firstMatch
        let added = change.descendants(matching: .any)["agents.connect.adds"].firstMatch
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 5) { UITestSupport.text(of: added).contains("read-only") },
            UITestSupport.text(of: added))
        XCTAssertTrue(UITestSupport.text(of: removes).contains("\"args\""), UITestSupport.text(of: removes))
        XCTAssertFalse(UITestSupport.text(of: removes).contains("\"command\""), "only the arguments change")
        change.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(change.exists, "Return saves nothing")
        XCTAssertEqual(try cursorEntry()?["args"] as? [String], ["mcp"])
        change.buttons["agents.connect.apply"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? self.cursorEntry()?["args"] as? [String]) == ["mcp", "--profile", "read-only"]
            })
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: home.appending(path: ".cursor/mcp.json.osmates-backup").path(percentEncoded: false)))

        window.descendants(matching: .any)["agents.apps.cursor"].firstMatch.rightClick()
        app.menuItems["Disconnect…"].click()
        sheet().buttons["agents.connect.apply"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? self.cursorEntry()) == nil })
    }

    // A fake `claude` in the test home's .local/bin logs its arguments and HOME.
    @MainActor
    func testConnectsClaudeCodeThroughItsCommand() throws {
        let bin = home.appending(path: ".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let log = home.appending(path: "claude.log")
        let script = "#!/bin/sh\necho \"HOME=$HOME $*\" >> '\(log.path(percentEncoded: false))'\n"
        try Data(script.utf8).write(to: bin.appending(path: "claude"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: bin.appending(path: "claude").path(percentEncoded: false))
        app.launch()
        _ = openAgents()
        SettingsUITestSupport.click("agents.apps.claude-code.connect", in: app)
        let connect = sheet()
        let command = connect.descendants(matching: .any)["agents.connect.command"].firstMatch
        XCTAssertTrue(command.waitForExistence(timeout: 10))
        XCTAssertTrue(UITestSupport.text(of: command).contains("mcp add-json -s user osmates"))
        connect.buttons["agents.connect.apply"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 70) {
                FileManager.default.fileExists(atPath: log.path(percentEncoded: false))
            })
        let logged = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(logged.contains("HOME=\(home.path) "), logged)
        XCTAssertTrue(logged.contains("mcp add-json -s user osmates"), logged)
        XCTAssertTrue(logged.contains(helper), logged)
    }

    // The pane is audited before the sheet, which dims it.
    @MainActor
    func testSaysWhereClaudeIsMissing() throws {
        app.launch()
        let window = openAgents()
        XCTAssertTrue(window.buttons["agents.apps.claude-code.connect"].waitForExistence(timeout: 10))
        try UITestSupport.audit(app, window: window)
        SettingsUITestSupport.click("agents.apps.claude-code.connect", in: app)
        let connect = sheet()
        let command = connect.staticTexts["agents.connect.terminal"]
        XCTAssertTrue(command.waitForExistence(timeout: 10))
        XCTAssertTrue(UITestSupport.text(of: command).hasSuffix("mcp install claude-code"))
        XCTAssertTrue(connect.buttons["agents.connect.terminal.copy"].exists)
        XCTAssertFalse(connect.buttons["agents.connect.apply"].isEnabled)
        try UITestSupport.audit(app, window: window)
        connect.buttons["agents.connect.cancel"].click()
    }

    // An app whose settings can't be read is under their own header, not Not Found.
    @MainActor
    func testAnUnreadableAppIsNeitherFoundNorMissing() throws {
        try Data("{\"mcpServers\": {\"osmates\": ".utf8).write(to: home.appending(path: ".cursor/mcp.json"))
        app.launch()
        let window = openAgents()
        let state = window.descendants(matching: .any)["agents.apps.cursor.state"].firstMatch
        XCTAssertTrue(state.waitForExistence(timeout: 10))
        XCTAssertTrue(UITestSupport.text(of: state).contains("mcp.json"), UITestSupport.text(of: state))
        XCTAssertTrue(window.staticTexts["Settings Can’t Be Read"].exists)
        try UITestSupport.audit(app, window: window)
    }

    // The welcome's agents page connects through the same sheet as this pane (ADR-0236 point 12).
    @MainActor
    func testTheWelcomeConnectsThroughTheSameSheet() throws {
        restoresDefault(UITestSupport.appDomain, WelcomeRecord.goalKey)
        app.launch()
        XCTAssertTrue(UITestSupport.library(of: app).waitForExistence(timeout: 30))
        app.menuBars.menuBarItems["Help"].click()
        app.menuItems["Welcome to OSMates"].click()
        let welcome = app.windows.containing(.any, identifier: "welcome.window").firstMatch
        XCTAssertTrue(welcome.waitForExistence(timeout: 10))
        let primary = welcome.descendants(matching: .any)["welcome.primary"].firstMatch
        let agents = welcome.descendants(matching: .any)["welcome.page.agents"].firstMatch
        for _ in 0..<6 where !agents.exists {
            let skip = welcome.descendants(matching: .any)["welcome.skip"].firstMatch
            skip.exists ? skip.click() : primary.click()
            XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { primary.isEnabled || agents.exists })
        }
        let connect = welcome.descendants(matching: .any)["welcome.agents.cursor.connect"].firstMatch
        XCTAssertTrue(connect.waitForExistence(timeout: 10))
        connect.click()
        XCTAssertTrue(app.descendants(matching: .any)["agents.connect.sheet"].firstMatch.waitForExistence(timeout: 10))
        app.typeKey(.escape, modifierFlags: [])
    }
}
