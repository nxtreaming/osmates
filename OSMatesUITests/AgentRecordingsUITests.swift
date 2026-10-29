import Foundation
import XCTest

// Recordings: one step per tool call with its screen, Quick Look, a program's output as text without escapes, and an
// export as the command line writes it (ADR-0107 points 10 to 12).
final class AgentRecordingsUITests: XCTestCase {
    private var app: XCUIApplication!
    private var made: [String] = []
    private var exports: [URL] = []

    override func setUp() async throws {
        continueAfterFailure = false
        app = await UITestSupport.launch()
    }

    override func tearDown() async throws {
        for name in made {
            UITestSupport.remove(name)
        }
        for folder in exports {
            try? FileManager.default.removeItem(at: folder)
        }
        await app?.terminate()
    }

    @MainActor
    func testShowsStepsScreensAndOutput() throws {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.createMachine(name, display: true)
        try UITestSupport.osmates("vm", "set", name, "--record", "on")
        try UITestSupport.osmates("vm", "start", name)
        let session = try UITestSupport.mcpSession(on: name)
        try session.call("screen_capture", ["vm": name])
        try session.call("input_actions", ["vm": name, "actions": [["action": "key", "key": "a"]]])
        try session.call(
            "vm_exec", ["vm": name, "argv": ["/bin/sh", "-c", #"printf 'hello \033[31mred\033[0m\n'"#]])
        session.end()

        let row = app.row(name)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        app.menuBars.menuBarItems["Machine"].click()
        app.menuItems["Show Recordings"].click()
        let recordings = app.tables["agents.recordings.table"]
        XCTAssertTrue(recordings.waitForExistence(timeout: 10))
        try app.performAccessibilityAudit()
        recordings.tableRows.firstMatch.doubleClick()

        let steps = app.tables["agents.recording.steps"]
        XCTAssertTrue(steps.waitForExistence(timeout: 20))
        let shown = try UITestSupport.osmates("recordings", "show", recordingID(name))
        for tool in ["screen_capture", "input_actions", "vm_exec"] {
            XCTAssertTrue(steps.staticTexts[tool].exists, tool)
            XCTAssertTrue(shown.contains(tool), tool)
        }
        steps.staticTexts["screen_capture"].click()
        let screen = app.images["agents.recording.screen"]
        XCTAssertTrue(screen.waitForExistence(timeout: 10))
        screen.click()
        screen.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(
            app.windows.containing(NSPredicate(format: "title BEGINSWITH %@", "\(name) step ")).firstMatch
                .waitForExistence(timeout: 10))
        app.typeKey(" ", modifierFlags: [])

        steps.staticTexts["vm_exec"].click()
        app.radioButtons["Output"].click()
        let output = app.textViews["agents.recording.output"]
        XCTAssertTrue(output.waitForExistence(timeout: 10))
        let text = output.value as? String ?? ""
        XCTAssertTrue(text.contains("hello red"), text)
        XCTAssertFalse(text.contains("\u{1B}"), "no escape reaches the text")
        try app.performAccessibilityAudit()

        let folder = FileManager.default.temporaryDirectory.appending(path: "export-\(UUID().uuidString)")
        exports.append(folder)
        app.buttons["agents.recording.export"].click()
        let panel = app.sheets.firstMatch
        XCTAssertTrue(panel.waitForExistence(timeout: 10))
        panel.typeKey("g", modifierFlags: [.command, .shift])
        panel.typeText(folder.path(percentEncoded: false) + "\r")
        panel.buttons["Save"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 30) {
                FileManager.default.fileExists(atPath: folder.appending(path: "trajectory.json").path)
            })
        let cli = FileManager.default.temporaryDirectory.appending(path: "export-cli-\(UUID().uuidString)")
        exports.append(cli)
        _ = try? UITestSupport.osmates(
            "recordings", "export", recordingID(name), "--to", cli.path(percentEncoded: false))
        for sub in ["images", "casts"] {
            let app = try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: sub).path).sorted()
            let command = try FileManager.default.contentsOfDirectory(atPath: cli.appending(path: sub).path).sorted()
            XCTAssertEqual(app, command, sub)
        }
    }

    private func recordingID(_ machine: String) throws -> String {
        let listing = try UITestSupport.osmates("recordings", "list", machine)
        return try XCTUnwrap(
            listing.split(whereSeparator: \.isWhitespace).first { $0.hasPrefix("rec-") }.map(String.init))
    }
}
