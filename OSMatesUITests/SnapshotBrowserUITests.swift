import OSMatesDomain
import XCTest

// A machine's Snapshots view in the library against the build's daemon (ADR-0079, ADR-0155 point 10).
final class SnapshotBrowserUITests: UITestCase {
    private var app: XCUIApplication!
    private var made: [String] = []

    override func setUp() async throws {
        app = await SnapshotsUITestSupport.launch()
    }

    override func tearDown() async throws {
        for name in made {
            UITestSupport.remove(name)
        }
        await app?.terminate()
    }

    // A running machine with "clean", "warm" and "paused", in its Snapshots view.
    @MainActor
    private func snapshotsView() throws -> (name: String, table: XCUIElement) {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try SnapshotsUITestSupport.machineWithSnapshots(name)
        return (name, SnapshotsUITestSupport.table(of: name, in: app))
    }

    @MainActor
    private func row(_ snapshot: String, in table: XCUIElement) -> XCUIElement {
        let row = SnapshotsUITestSupport.row(snapshot, in: table)
        XCTAssertTrue(row.waitForExistence(timeout: 10), snapshot)
        return row
    }

    @MainActor
    func testShowsEachSnapshotInTheTableColumns() throws {
        let (_, table) = try snapshotsView()
        XCTAssertEqual(table.label, "Snapshots")
        for title in ["Name", "Created", "Contents", "Origin", "Size", "Keep"] {
            XCTAssertTrue(table.buttons[title].exists || table.staticTexts[title].exists, title)
        }
        XCTAssertTrue(row("warm", in: table).staticTexts["Disk"].exists)
        XCTAssertTrue(row("clean", in: table).staticTexts["Manual"].exists)
        XCTAssertEqual(table.tableRows.count, 3)
    }

    // A paused machine's disk is as after a power cut.
    @MainActor
    func testACrashConsistentSnapshotSaysSoInItsRowAndTheInspector() throws {
        let (_, table) = try snapshotsView()
        let paused = row("paused", in: table)
        XCTAssertTrue(paused.staticTexts["Disk, as after a power cut"].exists)
        XCTAssertTrue((paused.value as? String)?.contains("as after a power cut") == true, "\(paused.value ?? "")")

        paused.click()

        let caveat = app.descendants(matching: .any)["snapshots.caveat"]
        XCTAssertTrue(caveat.waitForExistence(timeout: 10))
        XCTAssertTrue(UITestSupport.text(of: caveat).contains("did not write the machine’s cached data"))
        XCTAssertTrue(app.images["Screen of “paused”"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testTakesTheFirstSnapshotFromTheEmptyView() throws {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.createMachine(name)
        let table = SnapshotsUITestSupport.table(of: name, in: app)
        XCTAssertTrue(app.staticTexts["No Snapshots"].waitForExistence(timeout: 10))

        app.buttons["snapshots.emptyTake"].click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        let field = sheet.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.click()
        field.typeText("from the sheet")
        sheet.buttons["takeSnapshot.take"].click()

        XCTAssertTrue(SnapshotsUITestSupport.row("from the sheet", in: table).waitForExistence(timeout: 60))
        XCTAssertEqual(SnapshotsUITestSupport.names(of: name), ["from the sheet"])
    }

    @MainActor
    func testRevertAsksFirstAndCancelChangesNothing() throws {
        let (name, table) = try snapshotsView()
        row("clean", in: table).click()
        app.buttons["snapshots.revert"].click()

        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["Revert “\(name)” to “clean”?"].exists)
        XCTAssertTrue(
            alert.staticTexts.containing(UITestSupport.texts("CONTAINS", "saves the disk first")).firstMatch.exists)
        alert.buttons["Cancel"].click()

        XCTAssertEqual(UITestSupport.status(of: name)?.state, .running)
        XCTAssertEqual(SnapshotsUITestSupport.names(of: name).count, 3)
    }

    // With the table focused, Delete deletes the selected snapshot and ⌘⌫ deletes no machine: one key, one meaning.
    @MainActor
    func testTheDeleteKeyDeletesTheSnapshotWhileCommandDeleteIsOff() throws {
        let (name, table) = try snapshotsView()
        row("clean", in: table).click()
        let menu = SnapshotsUITestSupport.machineMenu(of: app)
        XCTAssertFalse(menu.menuItems["Delete Machine…"].isEnabled)
        app.typeKey(.escape, modifierFlags: [])

        app.typeKey(.delete, modifierFlags: .command)
        XCTAssertFalse(app.sheets.firstMatch.waitForExistence(timeout: 3), "⌘⌫ asks nothing in the table")
        // To the app, where the row's click put the focus; an element's typeKey may move it.
        app.typeKey(.delete, modifierFlags: [])

        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["Delete “clean”?"].exists)
        alert.buttons["Delete"].click()

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { SnapshotsUITestSupport.names(of: name) == ["warm", "paused"] })
        XCTAssertTrue(SnapshotsUITestSupport.row("clean", in: table).waitForNonExistence(timeout: 10))
        XCTAssertNotNil(UITestSupport.status(of: name))
    }

    // Quick Look shows the screen from a copy named after the snapshot, which goes once the preview closes.
    @MainActor
    func testSpaceShowsQuickLookAndItsCopyGoesWhenItCloses() throws {
        let (_, table) = try snapshotsView()
        row("warm", in: table).click()
        app.typeKey(" ", modifierFlags: [])

        XCTAssertTrue(app.windows["warm.png"].waitForExistence(timeout: 10))
        XCTAssertFalse(SnapshotsUITestSupport.quickLookCopies.isEmpty)
        app.typeKey(" ", modifierFlags: [])

        XCTAssertTrue(app.windows["warm.png"].waitForNonExistence(timeout: 10))
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { SnapshotsUITestSupport.quickLookCopies.isEmpty })
    }

    // The menu acts on the row it was opened on, not the selection (probe P6).
    @MainActor
    func testTheContextMenuActsOnTheClickedRow() throws {
        let (_, table) = try snapshotsView()
        row("warm", in: table).click()
        row("clean", in: table).rightClick()
        app.menuItems["Rename…"].click()

        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertTrue(sheet.staticTexts["Rename “clean”"].exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))

        row("warm", in: table).rightClick()
        app.menuItems["Quick Look"].click()
        XCTAssertTrue(app.windows["warm.png"].waitForExistence(timeout: 10))
        app.typeKey(" ", modifierFlags: [])
    }

    @MainActor
    func testReturnRenamesInASheetThatRefusesANameInUse() throws {
        let (name, table) = try snapshotsView()
        row("clean", in: table).click()
        app.typeKey(.return, modifierFlags: [])
        let field = app.sheets.textFields["renameSnapshot.name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))

        field.typeKey("a", modifierFlags: .command)
        field.typeText("warm")
        XCTAssertTrue(app.sheets.descendants(matching: .any)["renameSnapshot.problem"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.sheets.buttons["renameSnapshot.rename"].isEnabled)

        field.typeKey("a", modifierFlags: .command)
        field.typeText("fresh\r")

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { SnapshotsUITestSupport.names(of: name).contains("fresh") })
        XCTAssertTrue(SnapshotsUITestSupport.row("fresh", in: table).waitForExistence(timeout: 10))
    }

    @MainActor
    func testTheKeepColumnKeepsTheSnapshot() throws {
        let (name, table) = try snapshotsView()
        let keep = table.checkBoxes["Keep “clean”"]
        XCTAssertTrue(keep.waitForExistence(timeout: 10))

        keep.click()

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? SnapshotsUITestSupport.snapshots(of: name))?.first { $0.record.name == "clean" }?.record.isKept
                    == true
            })
    }

    @MainActor
    func testAutomaticSnapshotsOpensTheMachinesSettings() throws {
        _ = try snapshotsView()
        app.buttons["snapshots.automatic"].click()

        XCTAssertTrue(UITestSupport.machineSettingsWindow(in: app).waitForExistence(timeout: 10))
    }

    // The banner is gone: Machine > Undo Agent Session… takes the session back, and the table shows what it saved.
    @MainActor
    func testTheMachineMenuUndoesTheAgentSessionTheTableShows() throws {
        let (name, table) = try snapshotsView()
        let agent = try UITestSupport.mcpSession(on: name)
        defer { agent.end() }
        try agent.call("vm_exec", ["vm": name, "argv": ["touch", "/root/agent-was-here"], "wait_seconds": 30])
        XCTAssertTrue(
            table.tableRows.matching(NSPredicate(format: "label CONTAINS %@", "Agent Session")).firstMatch
                .waitForExistence(timeout: 10))

        SnapshotsUITestSupport.machineMenu(of: app).menuItems["Undo Agent Session…"].click()
        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Undo Session"].click()

        XCTAssertTrue(
            table.tableRows.matching(NSPredicate(format: "label BEGINSWITH %@", "Before undoing ")).firstMatch
                .waitForExistence(timeout: 120))
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 120) { UITestSupport.status(of: name)?.state == .running })
        XCTAssertThrowsError(try UITestSupport.osmates("vm", "exec", name, "--", "test", "-e", "/root/agent-was-here"))
    }

    // A copy a crash left is gone at the next launch.
    @MainActor
    func testALaunchEmptiesQuickLooksFolder() throws {
        app.terminate()
        let stray = SnapshotsUITestSupport.quickLookFolder.appending(path: UUID().uuidString)
            .appending(path: "left behind.png")
        try FileManager.default.createDirectory(
            at: stray.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: stray)

        app = SnapshotsUITestSupport.launch()

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                !FileManager.default.fileExists(atPath: stray.path(percentEncoded: false))
            })
    }
}
