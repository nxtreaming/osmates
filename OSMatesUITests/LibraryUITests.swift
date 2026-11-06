import ApplicationServices
import OSMatesDomain
import OSMatesPresentation
import XCTest

// The library window against the build's daemon: its sidebar, detail and menus (ADR-0047, ADR-0155).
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
        for destination in ["permissions", "activity", "recordings", "apps"] {
            XCTAssertTrue(UITestSupport.sidebarRow(destination, in: app).exists, destination)
        }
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
    func testStartsAMachineAndShowsItsThumbnail() throws {
        let name = try machine(display: true)
        select(name)

        app.buttons["toolbar.start"].click()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { UITestSupport.status(of: name)?.state == .running })
        XCTAssertTrue(app.images["Screen of \(name)"].firstMatch.waitForExistence(timeout: 30))
        // VZ's guest runs outside the worker (ADR-0076); only the worker's memory shows (ADR-0149).
        XCTAssertFalse(app.staticTexts["Guest CPU"].waitForExistence(timeout: 6))
        XCTAssertTrue(
            app.staticTexts.matching(UITestSupport.named("OSMates' Process")).firstMatch.waitForExistence(timeout: 15))
    }

    // DV-12: the detail says whether the machine starts at login, and its link opens Machine Settings at Power
    // (ADR-0123).
    @MainActor
    func testDetailShowsStartAtLogin() throws {
        let name = try machine()
        defer { _ = try? UITestSupport.osmates("vm", "set", name, "--no-start-at-login") }
        select(name)
        // A link-styled button, which macOS gives the link role.
        let row = app.links["library.startAtLogin"]
        UITestSupport.reveal(row, in: app.windows["library"])
        XCTAssertEqual(row.label, "Off")

        try UITestSupport.osmates("vm", "set", name, "--start-at-login")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { row.label == "On" })
        row.click()
        let window = app.windows.containing(.any, identifier: "settings.startAtLogin").firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertTrue(window.descendants(matching: .any)["settings.startAtLoginFooter"].exists)
    }

    // The detail names the agent that uses the machine; its Take Control pauses the agent and brings the machine's
    // window forward, and Resume Agent gives it back (ADR-0085).
    @MainActor
    func testShowsTheAgentAndTakesControl() throws {
        let name = try machine(display: true)
        try UITestSupport.osmates("vm", "start", name)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { UITestSupport.status(of: name)?.state == .running })
        let agent = try UITestSupport.mcpSession(on: name)
        defer { agent.end() }
        let click: [String: Any] = ["vm": name, "actions": [["action": "left_click", "coordinate": [600, 500]]]]
        XCTAssertFalse(try agent.answer("input_actions", click).isError)
        select(name)

        let take = app.buttons["library.control.take"]
        UITestSupport.reveal(take, in: app.windows["library"])
        XCTAssertTrue(app.descendants(matching: .any)["library.control.line"].exists)
        take.click()

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? agent.answer("input_actions", click))?.text.contains("The person took control") == true
            })
        let worker = UITestSupport.status(of: name)?.workerProcessIdentifier
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { UITestSupport.frontmostProcess() == worker })
        app.activate()
        let resume = app.buttons["library.control.resume"]
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        UITestSupport.reveal(resume, in: app.windows["library"])
        resume.click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? agent.answer("input_actions", click))?.isError == false })
    }

    // An engine machine that runs shows how busy it is, with the rest of its detail (ADR-0076).
    @MainActor
    func testShowsTheActivityOfARunningEngineMachine() async throws {
        // Async code on the main actor, where a failure must not stop the test (UITestCase).
        continueAfterFailure = true
        let work = FileManager.default.temporaryDirectory.appending(
            path: "osmates-ui-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        waitForTheLibrary()
        let spec = try await UITestSupport.startFirmwareMachine(UITestSupport.uniqueName("uiactivity"), in: work)
        defer {
            _ = try? UITestSupport.osmates("vm", "stop", "--force", spec.id.description)
            _ = UITestSupport.waitUntil(timeout: 60) { UITestSupport.status(of: spec.name)?.state.isFinal ?? true }
        }
        try UITestSupport.require(
            UITestSupport.waitUntil(timeout: 60) { UITestSupport.status(of: spec.name)?.state == .running },
            "\(spec.name) runs")

        select(spec.name)

        try UITestSupport.require(app.staticTexts["Guest CPU"].waitForExistence(timeout: 15), "the activity")
        XCTAssertTrue(app.staticTexts["Mac CPU"].exists)
        // The worker holds the guest's memory, which its figure counts (ADR-0149).
        XCTAssertTrue(app.staticTexts.matching(UITestSupport.named("In Use")).firstMatch.waitForExistence(timeout: 15))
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

    // A machine without a display says so, shows the address ssh dials and the command, and offers a terminal in
    // place of its window (ADR-0056).
    @MainActor
    func testHeadlessMachineOffersSSH() throws {
        let name = try machine()
        try UITestSupport.osmates("vm", "start", name)
        select(name)

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { UITestSupport.status(of: name)?.state == .running })
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { UITestSupport.status(ofRow: self.app.row(name)) == "Running" },
            UITestSupport.status(ofRow: app.row(name)))
        XCTAssertTrue(app.buttons["toolbar.shutDown"].waitForExistence(timeout: 10))
        let openTerminal = app.buttons["toolbar.openTerminal"]
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { openTerminal.exists && openTerminal.isEnabled })
        XCTAssertFalse(app.buttons["toolbar.showWindow"].exists)
        let address = app.staticTexts["detail.ssh.address"]
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { IPv4Address(UITestSupport.text(of: address)) != nil })
        let command = UITestSupport.text(of: app.staticTexts["detail.ssh.command"])
        XCTAssertTrue(command == "ssh \(name)" || command.hasSuffix("osmates' ssh \(name)"), command)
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
    func testShutDownLeavesAStoppedThumbnail() throws {
        let name = try machine(display: true)
        try UITestSupport.osmates("vm", "start", name)
        select(name)
        XCTAssertTrue(app.images["Screen of \(name)"].firstMatch.waitForExistence(timeout: 60))

        app.buttons["toolbar.shutDown"].click()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { UITestSupport.status(of: name)?.state == .stopped })
        XCTAssertTrue(app.images["Screen of \(name)"].firstMatch.waitForExistence(timeout: 10))

        // The picture comes from the bundle, also from an osmatesd that restarted to an app that loads anew.
        app.terminate()
        try UITestSupport.run(
            URL(filePath: "/bin/launchctl"), ["kickstart", "-k", "gui/\(getuid())/com.osmates.OSMates.Daemon"])
        app.launch()
        select(name)
        XCTAssertTrue(app.images["Screen of \(name)"].firstMatch.waitForExistence(timeout: 30))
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

    // ADR-0152: the Disc row of a shut-down machine records a disc for its next start, and Eject takes it out.
    @MainActor
    func testInsertsADiscIntoAShutDownMachine() throws {
        let name = try machine()
        select(name)
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "osmates-ui-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = try UITestSupport.discImage(labelled: "OSMUI", in: folder)
        func disc() -> URL? {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let info = (try? UITestSupport.osmates("vm", "info", name, "--json")).flatMap {
                try? decoder.decode(MachineInfo.self, from: Data($0.utf8))
            }
            return info?.discDrives?.first?.disc
        }

        let insert = app.buttons["library.disc.insert"]
        XCTAssertTrue(insert.waitForExistence(timeout: 5))
        insert.click()
        try UITestSupport.choose(image, in: app)

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { disc()?.lastPathComponent == image.lastPathComponent },
            "vm info's disc is \(disc()?.path ?? "none"), the app says "
                + "\(app.sheets.staticTexts.allElementsBoundByIndex.map(UITestSupport.text(of:)))")
        let discName = app.staticTexts["library.disc.name"]
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 5) {
                UITestSupport.text(of: discName).contains(image.lastPathComponent)
            }, "the row reads \(UITestSupport.text(of: discName))")
        app.buttons["library.disc.eject"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { disc() == nil })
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

    // ADR-0104: two macOS guests at once, so it runs only with the owner's exception to one guest at a time.
    @MainActor
    func testAThirdMacOSMachineWaitsForOneToStop() throws {
        let source = ProcessInfo.processInfo.environment["OSMATES_UITEST_MACOS_MACHINE"] ?? ""
        try XCTSkipIf(source.isEmpty, "OSMATES_UITEST_MACOS_MACHINE names a stopped macOS machine to clone")
        let names = (1...3).map { _ in UITestSupport.uniqueName("ui-q") }
        made += names
        for name in names {
            try UITestSupport.osmates("vm", "clone", source, name)
            try UITestSupport.osmates("vm", "set", name, "--memory", "4G")
        }
        for name in names.prefix(2) {
            try UITestSupport.osmates("vm", "start", name, "--wait", "agent")
        }
        select(names[2])

        app.buttons["toolbar.start"].click()

        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10))
        XCTAssertTrue(alert.buttons["OK"].exists)
        try UITestSupport.audit(app)
        alert.buttons["library.waitToStart"].click()
        XCTAssertTrue(app.staticTexts["Waiting to Start"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["library.cancelStart"].exists)
        try UITestSupport.osmates("vm", "stop", names[0])
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 120) { UITestSupport.status(of: names[2])?.state == .running })
    }

    @MainActor
    func testPassesTheAccessibilityAudit() throws {
        let name = try machine()
        select(name)

        try UITestSupport.audit(app)
        UITestSupport.reveal(app.links["library.startAtLogin"], in: app.windows["library"])
        try UITestSupport.audit(app)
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
