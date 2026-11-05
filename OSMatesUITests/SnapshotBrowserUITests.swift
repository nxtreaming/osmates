import OSMatesDomain
import XCTest

// A machine's Snapshots window against the build's daemon (ADR-0079).
final class SnapshotBrowserUITests: UITestCase {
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

    // A Debian machine with a display and two snapshots, the newer with its screen, in its Snapshots window.
    @MainActor
    private func snapshotsWindow() throws -> (name: String, window: XCUIElement) {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.createMachine(name, display: true)
        try UITestSupport.osmates("snapshot", "create", name, "--name", "clean")
        try UITestSupport.osmates("vm", "start", name, "--wait", "agent")
        try UITestSupport.osmates("snapshot", "create", name, "--name", "warm")
        let row = app.row(name)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        app.menuBars.menuBarItems["Machine"].click()
        app.menuItems["Show Snapshots"].click()
        let window = app.windows.containing(.any, identifier: "snapshots.list").firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        return (name, window)
    }

    @MainActor
    private func snapshotRow(_ name: String, in window: XCUIElement) -> XCUIElement {
        window.outlines["snapshots.list"].cells.containing(UITestSupport.texts("BEGINSWITH", name)).firstMatch
    }

    // The row's one element inside its cell, which reads the snapshot as VoiceOver does.
    @MainActor
    private func snapshotSummary(_ name: String, in window: XCUIElement) -> XCUIElement {
        snapshotRow(name, in: window).descendants(matching: .any).matching(UITestSupport.texts("BEGINSWITH", name))
            .firstMatch
    }

    @MainActor
    private func snapshotNames(of machine: String) throws -> [String] {
        try UITestSupport.osmates("snapshot", "list", machine).split(separator: "\n").map { line in
            let words = line.split(separator: " ", maxSplits: 1)
            return String(words.last?.split(separator: " (").first ?? "")
        }
    }

    @MainActor
    func testShowsRowsWithScreens() throws {
        let (_, window) = try snapshotsWindow()
        let warm = snapshotSummary("warm", in: window)
        XCTAssertTrue(warm.waitForExistence(timeout: 10))
        XCTAssertTrue(snapshotRow("clean", in: window).exists)
        XCTAssertTrue(UITestSupport.text(of: warm).contains("Disk"), UITestSupport.text(of: warm))
        XCTAssertEqual(window.outlines["snapshots.list"].label, "Snapshots")
    }

    @MainActor
    func testTakesASnapshotFromTheSheet() throws {
        let (name, window) = try snapshotsWindow()
        window.buttons["snapshots.take"].click()
        let field = app.textFields["takeSnapshot.name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("from the sheet")
        app.buttons["takeSnapshot.take"].click()

        XCTAssertTrue(snapshotRow("from the sheet", in: window).waitForExistence(timeout: 60))
        XCTAssertTrue(try snapshotNames(of: name).contains("from the sheet"))
    }

    @MainActor
    func testRevertAsksFirstAndCancelChangesNothing() throws {
        let (name, window) = try snapshotsWindow()
        snapshotRow("clean", in: window).click()
        window.buttons["snapshots.revert"].click()

        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(
            alert.staticTexts.containing(UITestSupport.texts("CONTAINS", "saves the disk first"))
                .firstMatch.exists)
        alert.buttons["Cancel"].click()

        XCTAssertEqual(UITestSupport.status(of: name)?.state, .running)
        XCTAssertEqual(try snapshotNames(of: name).count, 2)
    }

    @MainActor
    func testDeleteKeyAsksThenDeletes() throws {
        let (name, window) = try snapshotsWindow()
        snapshotRow("clean", in: window).click()
        // To the app, where the row's click put the focus; an element's typeKey may move it.
        app.typeKey(.delete, modifierFlags: [])

        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Delete"].click()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? self.snapshotNames(of: name)) == ["warm"] })
    }

    @MainActor
    func testSpaceShowsQuickLook() throws {
        let (_, window) = try snapshotsWindow()
        snapshotRow("warm", in: window).click()
        app.typeKey(" ", modifierFlags: [])

        XCTAssertTrue(app.windows["warm.png"].waitForExistence(timeout: 10))
        app.typeKey(" ", modifierFlags: [])
    }

    @MainActor
    func testReturnRenames() throws {
        let (name, window) = try snapshotsWindow()
        snapshotRow("clean", in: window).click()
        app.typeKey(.return, modifierFlags: [])
        let field = window.textFields["snapshots.rename"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeKey("a", modifierFlags: .command)
        field.typeText("fresh\r")

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? self.snapshotNames(of: name))?.contains("fresh") == true })
    }

    // An agent's change through `osmates mcp` takes the session's snapshot; the banner's Undo Session… takes it back
    // and saves the machine first.
    @MainActor
    func testBannerUndoesTheAgentSession() throws {
        let (name, window) = try snapshotsWindow()
        let agent = try UITestSupport.mcpSession(on: name)
        defer { agent.end() }
        try agent.call("vm_exec", ["vm": name, "argv": ["touch", "/root/agent-was-here"], "wait_seconds": 30])

        let undo = window.buttons["snapshots.undoSession"]
        XCTAssertTrue(undo.waitForExistence(timeout: 10))
        undo.click()
        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Undo Session"].click()

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 120) {
                (try? self.snapshotNames(of: name))?.contains { $0.hasPrefix("Before undoing ") } == true
            })
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 120) { UITestSupport.status(of: name)?.state == .running })
        XCTAssertThrowsError(try UITestSupport.osmates("vm", "exec", name, "--", "test", "-e", "/root/agent-was-here"))
    }
}
