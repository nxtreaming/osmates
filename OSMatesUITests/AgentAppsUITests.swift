import Foundation
import XCTest

// Apps: Connect, Change and Disconnect write only OSMates' entry, in a home of the test's own, which `-TestClientHome`
// gives a Debug app; `claude` is looked for only in its .local/bin (ADR-0107 point 2).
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
    func testConnectsChangesAndDisconnectsAnApp() throws {
        app.launch()
        let window = UITestSupport.openAgents(app, section: "apps")
        window.buttons["agents.apps.cursor.connect"].click()
        let connect = sheet()
        XCTAssertTrue(
            connect.staticTexts.containing(UITestSupport.texts("CONTAINS", helper)).firstMatch.exists,
            "the + lines name this build's osmates")
        try UITestSupport.audit(app, window: window)
        connect.buttons["agents.connect.apply"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? self.cursorEntry()) != nil })
        XCTAssertEqual(try cursorEntry()?["command"] as? String, helper)
        XCTAssertEqual(try cursorEntry()?["args"] as? [String], ["mcp"])
        XCTAssertTrue(
            window.descendants(matching: .any).matching(UITestSupport.texts("CONTAINS", "Connected with Full tools"))
                .firstMatch.waitForExistence(timeout: 10))

        window.buttons["agents.apps.cursor.connect"].click()
        let change = sheet()
        change.radioButtons["Read Only"].click()
        XCTAssertTrue(
            change.staticTexts.containing(UITestSupport.texts("CONTAINS", "read-only")).firstMatch
                .waitForExistence(timeout: 5))
        let removed = change.staticTexts.matching(UITestSupport.texts("BEGINSWITH", "Removed:"))
        XCTAssertEqual(removed.count, 1, "only the arguments change")
        let line = UITestSupport.text(of: removed.firstMatch)
        XCTAssertTrue(line.contains("\"args\""), line)
        XCTAssertEqual(change.staticTexts.matching(UITestSupport.texts("BEGINSWITH", "Added:")).count, 1)
        change.buttons["agents.connect.apply"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? self.cursorEntry()?["args"] as? [String]) == ["mcp", "--profile", "read-only"]
            })
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: home.appending(path: ".cursor/mcp.json.osmates-backup").path(percentEncoded: false)))

        window.buttons["agents.apps.cursor.connect"].rightClick()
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
        let window = UITestSupport.openAgents(app, section: "apps")
        window.buttons["agents.apps.claude-code.connect"].click()
        let connect = sheet()
        XCTAssertTrue(
            connect.staticTexts.containing(UITestSupport.texts("CONTAINS", "mcp add-json -s user osmates"))
                .firstMatch.exists)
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

    // The list is audited before the sheet, which dims it.
    @MainActor
    func testSaysWhereClaudeIsMissing() throws {
        app.launch()
        let window = UITestSupport.openAgents(app, section: "apps")
        XCTAssertTrue(window.buttons["agents.apps.claude-code.connect"].waitForExistence(timeout: 10))
        try UITestSupport.audit(app, window: window)
        window.buttons["agents.apps.claude-code.connect"].click()
        let connect = sheet()
        let command = connect.staticTexts["agents.connect.terminal"]
        XCTAssertTrue(command.waitForExistence(timeout: 10))
        XCTAssertTrue(UITestSupport.text(of: command).hasSuffix("mcp install claude-code"))
        XCTAssertTrue(connect.buttons["agents.connect.copy"].exists)
        XCTAssertFalse(connect.buttons["agents.connect.apply"].isEnabled)
        try UITestSupport.audit(app, window: window)
        connect.buttons["Cancel"].click()
    }
}
