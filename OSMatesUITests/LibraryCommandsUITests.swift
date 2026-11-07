import AppKit
import OSMatesDomain
import OSMatesPresentation
import XCTest

// SwiftUI refreshes a menu's state as it opens, so a test opens the menu before it reads an item (probe P2).
final class LibraryCommandsUITests: UITestCase {
    private var app: XCUIApplication!
    private var made: [String] = []

    override func setUp() async throws {
        app = await UITestSupport.application()
    }

    override func tearDown() async throws {
        for name in made {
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

    @MainActor
    private func select(_ name: String) {
        let row = app.row(name)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
    }

    @MainActor
    private func menuItem(_ menu: String, _ title: String) -> XCUIElement {
        let bar = app.menuBars.menuBarItems[menu]
        bar.click()
        return bar.menuItems[title]
    }

    @MainActor
    func testCommandOneAndTwoChooseTheMachinesView() throws {
        app.launch()
        let name = try machine()
        select(name)

        app.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(app.descendants(matching: .any)["snapshots.list"].waitForExistence(timeout: 10))
        app.typeKey("1", modifierFlags: .command)
        XCTAssertTrue(app.descendants(matching: .any)["snapshots.list"].waitForNonExistence(timeout: 10))
        XCTAssertTrue(
            app.descendants(matching: .any)["overview.status"].firstMatch.waitForExistence(timeout: 10), "Overview")

        XCTAssertTrue(menuItem("View", "Overview").isEnabled)
        XCTAssertTrue(app.menuBars.menuBarItems["View"].menuItems["Snapshots"].isEnabled)
        app.typeKey(.escape, modifierFlags: [])
    }

    // While the menu bar extra keeps the app open, the closed library comes back with ⌘0.
    @MainActor
    func testCommandZeroBringsTheLibraryBack() throws {
        app.launchArguments += ["-\(MenuBarPreference.key)", "YES"]
        app.launch()
        let library = UITestSupport.library(of: app)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(library.waitForNonExistence(timeout: 5))

        app.typeKey("0", modifierFlags: .command)

        XCTAssertTrue(library.waitForExistence(timeout: 10))
        XCTAssertTrue(menuItem("Window", "Library").exists)
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor
    func testCommandDeleteWithTheSidebarFocusedAsksToDelete() throws {
        app.launch()
        let name = try machine()
        select(name)
        XCTAssertTrue(menuItem("Machine", "Delete Machine…").isEnabled)
        app.typeKey(.escape, modifierFlags: [])

        app.typeKey(.delete, modifierFlags: .command)

        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["Delete “\(name)”?"].exists)
        alert.buttons["Cancel"].click()
        XCTAssertNotNil(UITestSupport.status(of: name))
    }

    // With the Snapshots table focused, ⌘⌫ deletes no machine: Delete is the table's.
    @MainActor
    func testCommandDeleteInTheSnapshotsViewDeletesNoMachine() throws {
        app.launch()
        let name = try machine()
        select(name)
        app.typeKey("2", modifierFlags: .command)
        let list = app.descendants(matching: .any)["snapshots.list"]
        XCTAssertTrue(list.waitForExistence(timeout: 10))
        list.click()

        XCTAssertFalse(menuItem("Machine", "Delete Machine…").isEnabled)
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey(.delete, modifierFlags: .command)

        XCTAssertFalse(app.sheets.firstMatch.waitForExistence(timeout: 3), "no Delete alert")
        XCTAssertNotNil(UITestSupport.status(of: name))
    }

    @MainActor
    func testMachineMenuSelectsActivityAndRecordingsForTheMachine() throws {
        let name = try machine()
        let other = try machine()
        try UITestSupport.record(on: name)
        try UITestSupport.record(on: other)
        app.launch()
        select(name)

        menuItem("Machine", "Show Agent Activity").click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { UITestSupport.sidebarRow("activity", in: self.app).isSelected })
        _ = UITestSupport.activityTable(of: app, timeout: 30)
        let picker = app.popUpButtons["library.machineFilter"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        let chosen = picker.value as? String ?? ""
        XCTAssertTrue(chosen.contains(name), chosen)

        select(name)
        menuItem("Machine", "Show Recordings").click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { UITestSupport.sidebarRow("recordings", in: self.app).isSelected })
        UITestSupport.expectRecordings(of: name, without: other, in: app)
    }

    @MainActor
    func testMachineMenuTakeSnapshotOpensItsSheetInTheSnapshotsView() throws {
        app.launch()
        let name = try machine()
        select(name)

        menuItem("Machine", "Take Snapshot…").click()

        XCTAssertTrue(app.descendants(matching: .any)["snapshots.list"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 10))
        app.typeKey(.escape, modifierFlags: [])
    }

    // File > Open… takes what Import Machine… took, in one panel.
    @MainActor
    func testFileOpenAsksForAFile() throws {
        app.launch()
        _ = UITestSupport.library(of: app)
        XCTAssertFalse(menuItem("File", "Import Machine…").exists)
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey("o", modifierFlags: .command)

        let panel = app.dialogs.firstMatch
        XCTAssertTrue(panel.waitForExistence(timeout: 10))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(panel.waitForNonExistence(timeout: 5))
    }

    // The selection and the machine's view come back after a quit, from the user's defaults (probe P2).
    @MainActor
    func testTheLibraryComesBackWhereItWasAfterAQuit() throws {
        restoresDefault(UITestSupport.appDomain, LibraryNavigation.selectionKey)
        restoresDefault(UITestSupport.appDomain, LibraryNavigation.machineViewKey)
        let reset = ["-\(LibraryNavigation.selectionKey)", "-\(LibraryNavigation.machineViewKey)"]
        var kept: [String] = []
        var index = app.launchArguments.startIndex
        while index < app.launchArguments.endIndex {
            if reset.contains(app.launchArguments[index]) {
                index += 2
            } else {
                kept.append(app.launchArguments[index])
                index += 1
            }
        }
        app.launchArguments = kept
        app.launch()
        let name = try machine()
        select(name)
        app.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(app.descendants(matching: .any)["snapshots.list"].waitForExistence(timeout: 10))

        app.terminate()
        app.launch()

        XCTAssertTrue(app.descendants(matching: .any)["snapshots.list"].waitForExistence(timeout: 30))
        XCTAssertTrue(app.row(name).isSelected)
    }
}
