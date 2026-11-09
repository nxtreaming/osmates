import Foundation
import XCTest

// Recordings: one step per tool call with its screen, Quick Look, a program's output as text without escapes, each
// step's details and a tree the agent read as an outline, an export as the command line writes it, a recording pushed
// on the list and left by navigation, and Activity's Show in Recording at the call's step (ADR-0107 points 10 to 12).
final class AgentRecordingsUITests: UITestCase {
    private var app: XCUIApplication!
    private var made: [String] = []
    private var exports: [URL] = []

    override func setUp() async throws {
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

    // The Steps column's words for the calls these tests make.
    static let capture = "Capture the screen"
    static let input = "Use the keyboard and pointer"
    static let exec = "Run a program"
    static let elements = "List the screen’s controls"

    @MainActor
    private func recordedSession() throws -> String {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.createMachine(name, display: true)
        try UITestSupport.osmates("vm", "set", name, "--record", "on")
        try UITestSupport.osmates("vm", "start", name)
        let session = try UITestSupport.mcpSession(on: name)
        try session.call("screen_capture", ["vm": name])
        try session.call("input_actions", ["vm": name, "actions": [["action": "key", "text": "a"]]])
        try session.call(
            "vm_exec", ["vm": name, "argv": ["/bin/sh", "-c", #"printf 'hello \033[31mred\033[0m\n'"#]])
        session.end()
        return name
    }

    @MainActor
    private func showRecordings(of name: String) {
        let row = app.row(name)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        let menu = app.menuBars.menuBarItems["Machine"]
        menu.click()
        menu.menuItems["Show Recordings"].click()
    }

    @MainActor
    func testShowsStepsScreensAndOutput() throws {
        let name = try recordedSession()
        showRecordings(of: name)
        // macOS 27 shows a SwiftUI Table as an outline.
        let recordings = app.outlines["agents.recordings.table"]
        XCTAssertTrue(recordings.waitForExistence(timeout: 10))
        try UITestSupport.audit(app)
        recordings.outlineRows.firstMatch.doubleClick()

        let steps = app.outlines["agents.recording.steps"]
        XCTAssertTrue(steps.waitForExistence(timeout: 20), "the recording is pushed on the list")
        XCTAssertFalse(recordings.exists)
        let shown = try UITestSupport.osmates("recordings", "show", recordingID(name))
        for (tool, words) in [("screen_capture", Self.capture), ("input_actions", Self.input), ("vm_exec", Self.exec)] {
            XCTAssertTrue(steps.staticTexts[words].exists, words)
            XCTAssertTrue(shown.contains(tool), tool)
        }
        let header = app.descendants(matching: .any)["agents.recording.header"]
        XCTAssertTrue(header.exists)
        for words in [name, "Linux", "Virtualization.framework"] {
            XCTAssertTrue(
                header.descendants(matching: .any).matching(UITestSupport.texts("==", words)).firstMatch.exists, words)
        }
        // Every step has its details: the call and each request osmatesd ran for it.
        steps.staticTexts[Self.input].click()
        app.radioButtons["Details"].click()
        let details = app.descendants(matching: .any)["agents.recording.details"].firstMatch
        XCTAssertTrue(details.waitForExistence(timeout: 10))
        XCTAssertTrue(details.staticTexts["JSON-RPC ID"].exists)
        XCTAssertTrue(
            details.staticTexts.matching(UITestSupport.texts("BEGINSWITH", "Request ")).firstMatch.exists,
            "the request's section")
        XCTAssertFalse(app.radioButtons["Tree"].exists, "a step without a tree has no Tree tab")
        try UITestSupport.audit(app)
        steps.staticTexts[Self.capture].click()
        let screen = app.images["agents.recording.screen"]
        XCTAssertTrue(screen.waitForExistence(timeout: 10))
        screen.click()
        screen.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(
            app.windows.containing(NSPredicate(format: "title BEGINSWITH %@", "\(name) step ")).firstMatch
                .waitForExistence(timeout: 10))
        app.typeKey(" ", modifierFlags: [])

        steps.staticTexts[Self.exec].click()
        app.radioButtons["Output"].click()
        let output = app.textViews["agents.recording.output"]
        XCTAssertTrue(output.waitForExistence(timeout: 10))
        let text = output.value as? String ?? ""
        XCTAssertTrue(text.contains("hello red"), text)
        XCTAssertFalse(text.contains("\u{1B}"), "no escape reaches the text")
        try UITestSupport.audit(app)

        let folder = FileManager.default.temporaryDirectory.appending(path: "export-\(UUID().uuidString)")
        exports.append(folder)
        app.buttons["agents.recording.export"].click()
        try UITestSupport.save(as: folder, in: app)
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
        // The export's alert: Escape is its OK.
        app.typeKey(.escape, modifierFlags: [])

        // The system's back button returns to the list.
        let back = app.toolbars.buttons.matching(UITestSupport.texts("==", "Back")).firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        back.click()
        XCTAssertTrue(recordings.waitForExistence(timeout: 10))
    }

    // A tree the agent read is an outline of its elements; opt in with OSMATES_UITEST_WINDOWS_MACHINE, a stopped Windows
    // machine whose clone signs in.
    @MainActor
    func testATreeTheAgentReadIsAnOutline() throws {
        let source = ProcessInfo.processInfo.environment["OSMATES_UITEST_WINDOWS_MACHINE"] ?? ""
        try XCTSkipIf(source.isEmpty, "OSMATES_UITEST_WINDOWS_MACHINE names a stopped Windows machine to clone")
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.osmates("vm", "clone", source, name)
        try UITestSupport.osmates("vm", "set", name, "--record", "on")
        try UITestSupport.osmates("vm", "start", name, "--wait", "agent")
        try UITestSupport.signIn(name)
        let session = try UITestSupport.mcpSession(on: name)
        try session.call("screen_elements", ["vm": name])
        session.end()

        showRecordings(of: name)
        let recordings = app.outlines["agents.recordings.table"]
        XCTAssertTrue(recordings.waitForExistence(timeout: 10))
        recordings.outlineRows.firstMatch.doubleClick()
        let steps = app.outlines["agents.recording.steps"]
        XCTAssertTrue(steps.waitForExistence(timeout: 20))
        steps.staticTexts[Self.elements].click()
        app.radioButtons["Tree"].click()
        let tree = app.outlines["agents.recording.tree"]
        XCTAssertTrue(tree.waitForExistence(timeout: 20))
        XCTAssertGreaterThan(tree.outlineRows.count, 0, "the tree's root elements")
        try UITestSupport.audit(app)
    }

    // Show Recordings for a machine leaves a recording open earlier for the list filtered to that machine.
    @MainActor
    func testNavigationLeavesAnOpenRecording() throws {
        let name = try recordedSession()
        let other = UITestSupport.uniqueName()
        made.append(other)
        try UITestSupport.createMachine(other)
        try UITestSupport.osmates("vm", "stop", name)
        showRecordings(of: name)
        let recordings = app.outlines["agents.recordings.table"]
        XCTAssertTrue(recordings.waitForExistence(timeout: 10))
        recordings.outlineRows.firstMatch.doubleClick()
        XCTAssertTrue(app.outlines["agents.recording.steps"].waitForExistence(timeout: 20))

        showRecordings(of: other)
        XCTAssertTrue(recordings.waitForExistence(timeout: 10), "the list, not the recording open before")
        XCTAssertEqual(app.popUpButtons["agents.recordings.machine"].value as? String, other)
        XCTAssertTrue(
            app.descendants(matching: .any)["agents.recordings.empty"].waitForExistence(timeout: 10),
            "no recording of the other machine")
        try UITestSupport.audit(app)
    }

    // Activity's inspector opens the recording at the step of the selected call.
    @MainActor
    func testShowInRecordingOpensTheCallsStep() throws {
        let name = try recordedSession()
        let window = UITestSupport.openAgents(app, section: "activity")
        let table = UITestSupport.activityTable(of: app, timeout: 20)
        let search = window.searchFields.firstMatch
        search.click()
        UITestSupport.paste("vm_exec \(name)", into: search)
        let call = table.cells.containing(UITestSupport.texts("==", Self.exec)).firstMatch
        XCTAssertTrue(call.waitForExistence(timeout: 20))
        call.click()
        let show = app.buttons["agents.activity.showInRecording"]
        XCTAssertTrue(show.waitForExistence(timeout: 10))
        show.click()

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { UITestSupport.sidebarRow("recordings", in: self.app).isSelected })
        let steps = app.outlines["agents.recording.steps"]
        XCTAssertTrue(steps.waitForExistence(timeout: 20))
        let selected = steps.outlineRows.matching(NSPredicate(format: "isSelected == true")).firstMatch
        XCTAssertTrue(selected.waitForExistence(timeout: 10))
        XCTAssertTrue(selected.staticTexts[Self.exec].exists, "the call's step is selected")
    }

    private func recordingID(_ machine: String) throws -> String {
        let listing = try UITestSupport.osmates("recordings", "list", machine)
        return try XCTUnwrap(
            listing.split(whereSeparator: \.isWhitespace).first { $0.hasPrefix("rec-") }.map(String.init))
    }
}
