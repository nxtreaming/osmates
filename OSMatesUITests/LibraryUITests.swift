import ApplicationServices
import OSMatesDomain
import OSMatesPresentation
import XCTest

// The library window against the build's daemon: its sidebar, toolbar and menus (ADR-0047, ADR-0155). A machine's
// Overview is MachineOverviewUITests'.
final class LibraryUITests: UITestCase {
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

    @MainActor
    private func machine(display: Bool = false) throws -> String {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.createMachine(name, display: display)
        return name
    }

    // osmatesd answered, so that what the CLI does next is what the app has to show.
    @MainActor
    private func waitForTheLibrary() {
        let newMachine = app.buttons["toolbar.newMachine"]
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { newMachine.exists && newMachine.isEnabled })
    }

    // What remains of a second since `start`.
    private func rest(ofASecondSince start: Date) -> TimeInterval {
        max(0, 1 - Date.now.timeIntervalSince(start))
    }

    @MainActor
    private func select(_ name: String) {
        let row = app.row(name)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.click()
    }

    @MainActor
    func testShowsRegisterWhenTheServiceIsNotRegistered() throws {
        app.terminate()
        try UITestSupport.run(
            UITestSupport.products.appending(path: "OSMates.app/Contents/MacOS/OSMates"), ["--unregister-daemon"])
        app.launch()

        let register = app.buttons["library.register"]
        XCTAssertTrue(register.waitForExistence(timeout: 10))
        register.click()
        XCTAssertTrue(app.buttons["toolbar.newMachine"].waitForExistence(timeout: 30))
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { (try? UITestSupport.listing()) != nil })
    }

    // A clone joins the library without a creation, so its row comes from the machine itself.
    @MainActor
    func testShowsAMachineTheCLICreatedWithinOneSecond() throws {
        let source = try machine()
        XCTAssertTrue(app.row(source).waitForExistence(timeout: 10))
        let name = UITestSupport.uniqueName()
        made.append(name)

        let started = Date.now
        try UITestSupport.osmates("vm", "clone", source, name)

        XCTAssertTrue(app.row(name).waitForExistence(timeout: rest(ofASecondSince: started)))
    }

    // An image the cache does not have, so that the creation is still downloading when the row shows.
    @MainActor
    func testShowsACreationTheCLIStartedWithinOneSecond() throws {
        UITestSupport.forget("fedora-44")
        let name = UITestSupport.uniqueName()
        made.append(name)
        waitForTheLibrary()

        let started = Date.now
        let creation = try UITestSupport.start(["vm", "create", name, "--image", "fedora-44", "--memory", "1G"])
        defer {
            creation.process.terminate()
            try? FileManager.default.removeItem(at: creation.errors)
        }

        let row = app.row(name)
        XCTAssertTrue(row.waitForExistence(timeout: rest(ofASecondSince: started)))
        // The row reads the creation's step after its name.
        let status = UITestSupport.status(ofRow: row)
        XCTAssertTrue(status.hasPrefix("Preparing") || status.hasPrefix("Downloading"), status)
    }

    // The window's one search field filters the sidebar while a machine or nothing is selected.
    @MainActor
    func testSearchFiltersTheSidebar() throws {
        let first = try machine()
        let second = try machine()
        XCTAssertTrue(app.row(second).waitForExistence(timeout: 5))

        let search = app.searchFields.firstMatch
        XCTAssertEqual(search.placeholderValue, "Search Machines")
        search.click()
        search.typeText(first)

        XCTAssertTrue(app.row(first).waitForExistence(timeout: 2))
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 2) { !self.app.row(second).exists })
        XCTAssertEqual(app.searchFields.count, 1, "one search field")
    }

    // A-D06: a search that hides the selected machine drops it, so neither the detail nor the menus act on it.
    @MainActor
    func testASearchThatHidesTheSelectionDropsIt() throws {
        let first = try machine()
        let second = try machine()
        select(first)

        let search = app.searchFields.firstMatch
        search.click()
        search.typeText(second)

        XCTAssertTrue(app.staticTexts["No Machine Selected"].waitForExistence(timeout: 5))
        let menu = app.menuBars.menuBarItems["Machine"]
        menu.click()
        XCTAssertFalse(menu.menuItems["Delete Machine…"].isEnabled)
        app.typeKey(.escape, modifierFlags: [])
    }

    // A search that leaves no machine says so, and Search Machines is the sidebar's.
    @MainActor
    func testASearchWithoutMatchesSaysSo() throws {
        let name = try machine()
        XCTAssertTrue(app.row(name).waitForExistence(timeout: 5))

        let search = app.searchFields.firstMatch
        search.click()
        search.typeText("zzz-\(name)")

        XCTAssertTrue(
            app.staticTexts.matching(UITestSupport.texts("BEGINSWITH", "No Results")).firstMatch
                .waitForExistence(timeout: 5))
    }

    // P2: the machines' query goes with their scope, so another destination brings every row back.
    @MainActor
    func testAnotherDestinationClearsTheMachinesSearch() throws {
        let name = try machine()
        XCTAssertTrue(app.row(name).waitForExistence(timeout: 5))
        let search = app.searchFields.firstMatch
        search.click()
        search.typeText("zzz-\(name)")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 2) { !self.app.row(name).exists })

        UITestSupport.sidebarRow("permissions", in: app).click()

        XCTAssertTrue(app.row(name).waitForExistence(timeout: 5))
        XCTAssertEqual(search.placeholderValue, "Search Permissions")
        XCTAssertNotEqual(search.value as? String, "zzz-\(name)")
    }

    // A spec file's machine shows under Not in Library while it runs (ADR-0155).
    @MainActor
    func testTheSidebarHasItsSections() async throws {
        continueAfterFailure = true
        let work = FileManager.default.temporaryDirectory.appending(
            path: "osmates-ui-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        waitForTheLibrary()
        let spec = try await UITestSupport.startFirmwareMachine(UITestSupport.uniqueName("uisection"), in: work)
        defer {
            _ = try? UITestSupport.osmates("vm", "stop", "--force", spec.id.description)
            _ = UITestSupport.waitUntil(timeout: 60) { UITestSupport.status(of: spec.name)?.state.isFinal ?? true }
        }

        let sidebar = app.outlines["library.sidebar"]
        try UITestSupport.require(app.row(spec.name).waitForExistence(timeout: 30), "\(spec.name)'s row")
        for header in ["Machines", "Not in Library", "Agents"] {
            XCTAssertTrue(sidebar.staticTexts[header].exists, "\(header) is a section of the sidebar")
        }
        for destination in ["permissions", "activity", "recordings"] {
            XCTAssertTrue(UITestSupport.sidebarRow(destination, in: app).exists, destination)
        }
        XCTAssertFalse(UITestSupport.sidebarRow("apps", in: app).exists, "Apps is in Settings > Agents")
        XCTAssertFalse(sidebar.staticTexts["Temporary"].exists, "no throwaway clone, no section")
    }

    // The Agents window's sections are destinations of the library: one window, one search field.
    @MainActor
    func testAgentsDestinationsShowInTheLibrary() throws {
        let window = UITestSupport.openAgents(app, section: "activity")

        _ = UITestSupport.activityTable(of: app, timeout: 30)
        XCTAssertEqual(app.windows.count, 1, "no Agents window")
        XCTAssertEqual(window.searchFields.firstMatch.placeholderValue, "Search Activity")
        XCTAssertEqual(app.searchFields.count, 1)
        UITestSupport.sidebarRow("recordings", in: app).click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 5) {
                window.searchFields.firstMatch.placeholderValue == "Search Recordings"
            })
    }

    @MainActor
    func testShowWindowBringsTheWorkersWindowForward() throws {
        try XCTSkipUnless(AXIsProcessTrusted(), UITestSupport.notTrusted)
        let name = try machine(display: true)
        try UITestSupport.osmates("vm", "start", name)
        let worker = try XCTUnwrap(
            UITestSupport.waitUntil(timeout: 60) { UITestSupport.status(of: name)?.workerProcessIdentifier != nil }
                ? UITestSupport.status(of: name)?.workerProcessIdentifier : nil)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { !UITestSupport.windowsOnScreen(of: worker).isEmpty })
        XCTAssertEqual(UITestSupport.closeWindows(of: worker), .success, UITestSupport.notTrusted)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { UITestSupport.windowsOnScreen(of: worker).isEmpty })
        app.activate()
        select(name)

        app.buttons["toolbar.showWindow"].click()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { UITestSupport.frontmostProcess() == worker })
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { !UITestSupport.windowsOnScreen(of: worker).isEmpty })
        // ADR-0074: osmatesd had the window take the person's keys before the library yielded to it, no click needed.
        let display = UITestSupport.machineWindow(name, of: XCUIApplication(url: MachineWindowUITestCase.workerApp))
            .descendants(matching: .any)["machine-display"]
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (display.value as? String)?.hasPrefix("Keyboard captured") == true },
            "\(String(describing: display.value))")
        XCTAssertEqual(UITestSupport.activationsWithoutThePerson(of: name), [])
    }

    // Terminal's check of which apps may open documents in it is not documented: this is its canary. The session
    // shows in the guest; stopping the machine ends it, and the terminal's window stays as its profile has it.
    @MainActor
    func testOpenInTerminalReachesTheMachine() throws {
        let name = try machine()
        try UITestSupport.osmates("vm", "start", name, "--wait", "agent")
        select(name)
        let openTerminal = app.buttons["toolbar.openTerminal"]
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { openTerminal.exists && openTerminal.isEnabled })

        openTerminal.click()

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 60) {
                ((try? UITestSupport.osmates("vm", "exec", name, "--", "who")) ?? "").contains("pts/")
            }, "no ssh session in the guest")
        try UITestSupport.osmates("vm", "stop", name)
    }

    @MainActor
    func testDeleteAsksAndCancelKeepsTheMachine() throws {
        let name = try machine()
        select(name)

        app.typeKey(.delete, modifierFlags: .command)
        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["Delete “\(name)”?"].exists)
        alert.buttons["Cancel"].click()

        XCTAssertTrue(app.row(name).exists)
        XCTAssertNotNil(UITestSupport.status(of: name))
    }

    @MainActor
    func testReturnInTheDeleteAlertDeletesNothing() throws {
        let name = try machine()
        select(name)

        app.typeKey(.delete, modifierFlags: .command)
        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        app.typeKey(.return, modifierFlags: [])

        XCTAssertTrue(alert.exists, "no button is the default")
        XCTAssertNotNil(UITestSupport.status(of: name))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !alert.exists })
        XCTAssertNotNil(UITestSupport.status(of: name))
    }

    @MainActor
    func testDeleteRemovesTheMachine() throws {
        let name = try machine()
        select(name)

        app.typeKey(.delete, modifierFlags: .command)
        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Delete"].click()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { !self.app.row(name).exists })
        XCTAssertNil(UITestSupport.status(of: name))
    }

    @MainActor
    func testMenuCommandsFollowTheSelection() throws {
        let name = try machine()
        select(name)

        // The engine's machineMenu placement: every action listed, those that are off disabled (ADR-0155).
        let menu = app.menuBars.menuBarItems["Machine"]
        menu.click()
        XCTAssertTrue(menu.menuItems["Start"].isEnabled)
        XCTAssertFalse(menu.menuItems["Shut Down"].isEnabled)
        XCTAssertFalse(menu.menuItems["Pause"].isEnabled)
        XCTAssertFalse(menu.menuItems["Suspend"].isEnabled)
        XCTAssertTrue(menu.menuItems["Take Snapshot…"].isEnabled)
        XCTAssertTrue(menu.menuItems["Machine Settings…"].isEnabled)
        XCTAssertTrue(menu.menuItems["Delete Machine…"].isEnabled)
        XCTAssertFalse(menu.menuItems["Export Disk…"].exists, "cut from the app for the beta")
        app.typeKey(.escape, modifierFlags: [])
    }

    // A machine's context menu has the engine's libraryContextMenu placement, actions that are off left out.
    @MainActor
    func testTheContextMenuHasTheMachinesActions() throws {
        let name = try machine()
        let row = app.row(name)
        XCTAssertTrue(row.waitForExistence(timeout: 5))

        row.rightClick()

        XCTAssertTrue(app.menuItems["Start"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.menuItems["Take Snapshot…"].exists)
        XCTAssertTrue(app.menuItems["Machine Settings…"].exists)
        XCTAssertTrue(app.menuItems["Delete Machine…"].exists)
        XCTAssertFalse(app.menuItems["Shut Down"].exists, "off, so left out")
        app.typeKey(.escape, modifierFlags: [])
    }

    // The sidebar has no beta footer: About says the version and Help has Known Issues (ADR-0155).
    @MainActor
    func testKnownIssuesIsInHelp() throws {
        waitForTheLibrary()
        XCTAssertFalse(app.staticTexts["library.betaFooter"].exists)

        let help = app.menuBars.menuBarItems["Help"]
        help.click()
        XCTAssertTrue(help.menuItems["Known Issues"].exists)
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor
    func testTheEmptyLibraryPassesTheAccessibilityAudit() throws {
        app.terminate()
        app = UITestSupport.application()
        app.launchArguments += ["-TestEmptyLibrary", "YES"]
        app.launch()
        let window = app.windows["library"]
        XCTAssertTrue(window.buttons["library.emptyNewMachine"].waitForExistence(timeout: 30), "the empty library")
        XCTAssertTrue(window.staticTexts["No Machines"].exists)

        try UITestSupport.audit(app, window: window)
    }
}
