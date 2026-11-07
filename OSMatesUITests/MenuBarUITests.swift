import AppKit
import OSMatesDomain
import OSMatesPresentation
import XCTest

// ADR-0111, ADR-0155: the menu bar extra against the build's daemon. Each test runs at most one machine, which it makes
// with the CLI and deletes; the Windows test clones the stopped machine OSMATES_UITEST_WINDOWS_MACHINE names. The menu
// shows what the library had when it opened, so a test opens it again after each change. Its identifiers name a
// machine by its ID (B-D28).
final class MenuBarUITests: UITestCase {
    private var app: XCUIApplication!
    private var made: [String] = []

    override func tearDown() async throws {
        for name in made {
            UITestSupport.remove(name)
        }
        await app?.terminate()
    }

    // The library's New Machine is there before it is read: reading a missing element fails at once.
    @MainActor
    private func launch(menuBarExtra: Bool = true) {
        app = UITestSupport.launch(menuBarExtra: menuBarExtra)
        let newMachine = app.buttons["toolbar.newMachine"]
        XCTAssertTrue(newMachine.waitForExistence(timeout: 30), "the library at launch")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { newMachine.isEnabled })
    }

    @MainActor
    private func machine(display: Bool = true) throws -> String {
        let name = UITestSupport.uniqueName("ui-menu")
        made.append(name)
        try UITestSupport.createMachine(name, display: display)
        return name
    }

    private func state(of name: String) -> VirtualMachineState? {
        UITestSupport.status(of: name)?.state
    }

    // What the menu's identifiers name the machine by, which a rename keeps.
    private func id(of name: String) -> String {
        UITestSupport.status(of: name)?.id.description ?? name
    }

    // The Machine menu and the Agents window's menus share titles, so only under `menu`.
    @MainActor
    private func item(_ identifier: String, title: String, in menu: XCUIElement) -> XCUIElement {
        let found = menu.menuItems[identifier].firstMatch
        return found.exists ? found : menu.menuItems[title].firstMatch
    }

    @MainActor
    private func closeLibrary() {
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(app.descendants(matching: .any)["library.sidebar"].waitForNonExistence(timeout: 5))
    }

    @MainActor
    private func closeMenu() {
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey(.escape, modifierFlags: [])
    }

    // The machine's item in a menu opened now, with its submenu open.
    @MainActor
    private func openMachine(_ name: String) -> XCUIElement? {
        let menu = UITestSupport.openMenuBarExtra(app)
        let machine = item("menuBar.machine.\(id(of: name))", title: name, in: menu)
        guard machine.waitForExistence(timeout: 2) else { return nil }
        machine.hover()
        return machine
    }

    // Whether the machine's submenu offers the action, in a menu opened now.
    @MainActor
    private func offers(_ kind: String, _ title: String, on name: String) -> Bool {
        defer { closeMenu() }
        guard let machine = openMachine(name) else { return false }
        return item("menuBar.\(kind).\(id(of: name))", title: title, in: machine).waitForExistence(timeout: 2)
    }

    @MainActor
    private func choose(_ kind: String, _ title: String, on name: String) {
        guard let machine = openMachine(name) else {
            XCTFail("\(name) is not listed")
            return
        }
        let action = item("menuBar.\(kind).\(id(of: name))", title: title, in: machine)
        XCTAssertTrue(action.waitForExistence(timeout: 5), "\(title) on \(name)")
        action.click()
    }

    // The Start submenu's item, once that submenu shows.
    @MainActor
    private func startItem(_ name: String) -> XCUIElement {
        let menu = UITestSupport.openMenuBarExtra(app)
        let start = item("menuBar.startMenu", title: "Start", in: menu)
        XCTAssertTrue(start.waitForExistence(timeout: 5), "the Start submenu")
        start.hover()
        return item("menuBar.start.\(id(of: name))", title: name, in: start)
    }

    // The submenu's first line, the machine's phase, then a line for each of its overlays.
    @MainActor
    private func lines(of name: String) -> [String]? {
        defer { closeMenu() }
        guard let machine = openMachine(name) else { return nil }
        let id = id(of: name)
        let status = machine.menuItems["menuBar.status.\(id)"].firstMatch
        guard status.waitForExistence(timeout: 2) else { return nil }
        let details = machine.menuItems.matching(identifier: "menuBar.detail.\(id)").allElementsBoundByIndex
        return ([status] + details).map { $0.title.isEmpty ? $0.label : $0.title }
    }

    @MainActor
    private func status(of name: String) -> String? {
        lines(of: name)?.first
    }

    // Finder in front, as the person works in another app.
    @MainActor
    private func bringFinderForward() {
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        finder.activate()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { finder.state == .runningForeground })
    }

    // "Claude Code asks for permission…" for one question, "2 questions are waiting…" for more (design 7.2).
    @MainActor
    private var questionItem: XCUIElement {
        app.menuItems.matching(
            NSPredicate(
                format: "identifier == %@ OR title ENDSWITH %@ OR title ENDSWITH %@", "menuBar.question",
                "for permission…", "are waiting…"
            )
        ).firstMatch
    }

    @MainActor
    func testIsOffUntilTurnedOnInSettings() throws {
        restoresDefault(UITestSupport.appDomain, MenuBarPreference.key)
        UITestSupport.SavedDefault.remove(domain: UITestSupport.appDomain, key: MenuBarPreference.key)
        app = UITestSupport.launch()
        let statusItem = UITestSupport.statusItem(of: app)
        XCTAssertFalse(statusItem.waitForExistence(timeout: 3), "off until the person turns it on")

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.toolbars.buttons["General"].waitForExistence(timeout: 10))
        app.toolbars.buttons["General"].click()
        let toggle = app.descendants(matching: .any)["settings.menuBarExtra"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        let settings = app.windows.containing(.any, identifier: "settings.menuBarExtra").firstMatch
        UITestSupport.reveal(toggle, in: settings)
        toggle.click()
        XCTAssertTrue(statusItem.waitForExistence(timeout: 2), UITestSupport.statusItemHidden)
        UITestSupport.reveal(toggle, in: settings)
        toggle.click()
        XCTAssertTrue(statusItem.waitForNonExistence(timeout: 2))
    }

    @MainActor
    func testListsAMachineTheCLIStarted() throws {
        launch()
        let name = try machine()
        try UITestSupport.osmates("vm", "start", name)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { self.state(of: name) == .running })

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.status(of: name) == "Running" })
    }

    // Suspend shows once the worker can save the machine: on Virtualization.framework with a display, after the
    // guest's agent named its USB controllers (ADR-0079 point 13).
    @MainActor
    func testPausesResumesSuspendsAndShutsDown() throws {
        launch()
        let name = try machine()
        let (start, errors) = try UITestSupport.start(["vm", "start", name, "--wait", "agent"])
        defer {
            start.terminate()
            try? FileManager.default.removeItem(at: errors)
        }
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 60) { self.state(of: name) == .running },
            "vm start: \(String(decoding: (try? Data(contentsOf: errors)) ?? Data(), as: UTF8.self))")
        XCTAssertFalse(offers("suspend", "Suspend", on: name), "not before the agent answers")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 120) { !start.isRunning })
        XCTAssertEqual(start.terminationStatus, 0)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.offers("suspend", "Suspend", on: name) })

        choose("pause", "Pause", on: name)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 2) { self.state(of: name) == .paused })
        XCTAssertTrue(offers("resume", "Resume", on: name))
        choose("resume", "Resume", on: name)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 2) { self.state(of: name) == .running })

        choose("suspend", "Suspend", on: name)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { self.state(of: name) == .suspended })
        let resume = startItem(name)
        XCTAssertTrue(resume.waitForExistence(timeout: 5), "a suspended machine is under Start")
        resume.click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { self.state(of: name) == .running })
        XCTAssertNoThrow(try UITestSupport.osmates("vm", "exec", name, "--", "true"), "the agent answers")

        choose("shutDown", "Shut Down", on: name)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { self.state(of: name) == .stopped })
        let menu = UITestSupport.openMenuBarExtra(app)
        XCTAssertFalse(item("menuBar.machine.\(id(of: name))", title: name, in: menu).waitForExistence(timeout: 2))
        closeMenu()
    }

    // The engine's End Agent Session, in the agent's group with Take Control (ADR-0155 point 6).
    @MainActor
    func testEndsAnAgentsSession() throws {
        launch()
        let name = try machine()
        try UITestSupport.osmates("vm", "start", name, "--wait", "agent")
        let agent = try UITestSupport.mcpSession(on: name)
        defer { agent.end() }
        let click: [String: Any] = ["vm": name, "actions": [["action": "left_click", "coordinate": [600, 500]]]]
        XCTAssertFalse(try agent.answer("input_actions", click).isError)
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 5) { self.offers("endAgentSession", "End Agent Session", on: name) })

        choose("endAgentSession", "End Agent Session", on: name)

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { UITestSupport.status(of: name)?.control == nil })
        XCTAssertFalse(offers("endAgentSession", "End Agent Session", on: name))
        XCTAssertFalse(offers("takeControl", "Take Control", on: name))
    }

    // A paused machine's first line says what holds it; the agent and the microphone have lines of their own.
    @MainActor
    func testAPausedMachinesLinesSayWhatHoldsIt() throws {
        launch()
        let name = try machine()
        try UITestSupport.osmates("vm", "start", name)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { self.state(of: name) == .running })
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.status(of: name) == "Running" })

        try UITestSupport.osmates("vm", "pause", name)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.status(of: name) == "Paused" })
        XCTAssertTrue(offers("resume", "Resume", on: name))
    }

    // ADR-0074: with Finder in front, the extra makes OSMates active, then the worker's window comes forward and takes
    // the keys; Take Control pauses the agent first (ADR-0085).
    @MainActor
    func testShowWindowAndTakeControlBringTheWorkerForward() throws {
        launch()
        let name = try machine()
        try UITestSupport.osmates("vm", "start", name, "--wait", "agent")
        let worker = try XCTUnwrap(UITestSupport.status(of: name)?.workerProcessIdentifier)
        bringFinderForward()

        choose("showWindow", "Show Window", on: name)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { UITestSupport.frontmostProcess() == worker })
        let display = UITestSupport.machineWindow(name, of: XCUIApplication(url: MachineWindowUITestCase.workerApp))
            .descendants(matching: .any)["machine-display"]
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (display.value as? String)?.hasPrefix("Keyboard captured") == true },
            "\(String(describing: display.value))")

        let agent = try UITestSupport.mcpSession(on: name)
        defer { agent.end() }
        let click: [String: Any] = ["vm": name, "actions": [["action": "left_click", "coordinate": [600, 500]]]]
        XCTAssertFalse(try agent.answer("input_actions", click).isError)
        bringFinderForward()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 5) {
                self.lines(of: name)?.contains { $0.hasSuffix("is using it") } == true
            })

        choose("takeControl", "Take Control", on: name)
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? agent.answer("input_actions", click))?.text.contains("The person took control") == true
            })
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { UITestSupport.frontmostProcess() == worker })
        XCTAssertEqual(UITestSupport.activationsWithoutThePerson(of: name), [])
    }

    // The canary of SwiftUI taking the delegate's answer over its primary window's quit (ADR-0111).
    @MainActor
    func testClosingTheLibraryKeepsOSMatesWhileTheExtraIsOn() throws {
        launch()
        closeLibrary()
        Thread.sleep(forTimeInterval: 5)
        XCTAssertTrue([.runningForeground, .runningBackground].contains(app.state))
        XCTAssertTrue(UITestSupport.statusItem(of: app).exists, UITestSupport.statusItemHidden)

        let name = try machine()
        try UITestSupport.osmates("vm", "start", name)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { self.state(of: name) == .running })
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.status(of: name) != nil })

        bringFinderForward()
        // A program with no user runs as root, which needs exec_admin.
        let session = try UITestSupport.mcpSession(on: name, scopes: AgentScope.allCases.filter { $0 != .execAdmin })
        defer { session.end() }
        _ = try session.start("vm_exec", ["vm": name, "argv": ["true"]])
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                UITestSupport.openMenuBarExtra(self.app)
                defer { self.closeMenu() }
                return self.questionItem.waitForExistence(timeout: 1)
            })
        UITestSupport.openMenuBarExtra(app)
        questionItem.click()
        XCTAssertTrue(app.descendants(matching: .any)["question.window"].waitForExistence(timeout: 10))
        app.buttons["question.deny"].click()

        closeLibrary()
        let menu = UITestSupport.openMenuBarExtra(app)
        item("menuBar.showLibrary", title: "Show Library", in: menu).click()
        XCTAssertTrue(app.descendants(matching: .any)["library.sidebar"].waitForExistence(timeout: 5))
    }

    // In front means active with the Agent Question window shown: active without it, a question opens that window
    // (ADR-0077, ADR-0155 point 11).
    @MainActor
    func testAQuestionWithTheLibraryClosedOpensItsWindow() throws {
        launch()
        let name = try machine()
        let other = try machine()
        let session = try UITestSupport.mcpSession(on: name)
        defer { session.end() }
        closeLibrary()
        XCTAssertEqual(app.state, .runningForeground)

        _ = try session.start("vm_info", ["vm": other])

        let library = app.descendants(matching: .any)["library.sidebar"]
        XCTAssertTrue(
            app.descendants(matching: .any)["question.window"].waitForExistence(timeout: 5),
            "library shown: \(library.exists), app state \(app.state.rawValue)")
        app.buttons["question.deny"].click()
    }

    // Every question that waits counts, and the item opens the Agent Question window at the first; the window says how
    // many more wait (design 7.2, ADR-0155 point 11).
    @MainActor
    func testTwoQuestionsSayHowManyWait() throws {
        launch()
        let name = try machine()
        let other = try machine()
        let third = try machine()
        let first = try UITestSupport.mcpSession(on: name)
        defer { first.end() }
        let second = try UITestSupport.mcpSession(on: other)
        defer { second.end() }
        bringFinderForward()

        _ = try first.start("vm_info", ["vm": third])
        _ = try second.start("vm_info", ["vm": name])

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                UITestSupport.openMenuBarExtra(self.app)
                defer { self.closeMenu() }
                return self.questionItem.waitForExistence(timeout: 1)
                    && self.questionItem.title == "2 questions are waiting…"
            })
        UITestSupport.openMenuBarExtra(app)
        questionItem.click()
        XCTAssertTrue(app.descendants(matching: .any)["question.window"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["question.waiting"].exists, "1 more waiting")
        app.buttons["question.deny"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 5) { !self.app.descendants(matching: .any)["question.waiting"].exists })
        app.buttons["question.deny"].click()
    }

    // A paired Mac's question's link that no question matches brings the library back; one that matches opens the
    // Agent Question window (ADR-0151 point 7, AgentQuestionsTests).
    @MainActor
    func testAPairedMacsQuestionsLinkWithTheLibraryClosedOpensTheLibrary() throws {
        launch()
        closeLibrary()

        try UITestSupport.open(RemoteApprovalLink(mac: RemoteDeviceID(), question: ApprovalID()).url)

        XCTAssertTrue(app.descendants(matching: .any)["library.sidebar"].waitForExistence(timeout: 5))
    }

    // ADR-0093 point 17, through the Debug build's TestUpdatePlan, as UpdateSheetUITests serve it.
    @MainActor
    func testFinishUpdatingWithTheLibraryClosed() throws {
        let sheet = try launchWithAnUpdateLater()
        closeLibrary()

        let menu = UITestSupport.openMenuBarExtra(app)
        let finish = item("menuBar.update", title: "Finish Updating OSMates…", in: menu)
        XCTAssertTrue(finish.waitForExistence(timeout: 5) && finish.isEnabled)
        finish.click()

        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
    }

    // The call to finish's click opens the update's link in this copy, which brings the library with the sheet.
    @MainActor
    func testTheUpdatesLinkOpensTheLibraryWithItsSheet() throws {
        let sheet = try launchWithAnUpdateLater()
        closeLibrary()

        try UITestSupport.open(UpdateModel.link)

        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
    }

    // An update that can be finished, whose sheet the person put off; the plan's file goes with the test.
    @MainActor
    private func launchWithAnUpdateLater() throws -> XCUIElement {
        let folder = FileManager.default.temporaryDirectory.appending(path: "menu-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let plan = folder.appending(path: "plan.json")
        try Data(UpdateSheetUITests.plan.utf8).write(to: plan)
        app = UITestSupport.application()
        app.launchArguments += ["-TestUpdatePlan", plan.path, "-\(MenuBarPreference.key)", "YES"]
        app.launch()
        let sheet = app.descendants(matching: .any)["update.sheet"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 20))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 10))
        return sheet
    }

    // ADR-0104 point 11: a Debug osmatesd asks for more room than the Mac has, and the library opens with the alert.
    @MainActor
    func testARefusedStartOpensTheLibraryWithItsAlert() throws {
        launch()
        let name = try machine()
        restoresDefault(UITestSupport.daemonDomain, "TestRoomToRun")
        try UITestSupport.setDaemonDefault("TestRoomToRun", 1_000_000_000_000_000)
        closeLibrary()

        let start = startItem(name)
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        start.click()

        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["\(name) could not start"].exists)
        XCTAssertTrue(alert.buttons["OK"].exists)
        XCTAssertTrue(app.row(name).isSelected)
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5), "OK is the default")
        XCTAssertEqual(state(of: name), .stopped)
    }

    @MainActor
    func testClosingTheLibraryQuitsWhileTheExtraIsOff() throws {
        launch(menuBarExtra: false)
        let name = try machine(display: false)
        try UITestSupport.osmates("vm", "start", name)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { self.state(of: name) == .running })

        app.typeKey("w", modifierFlags: .command)

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.app.state == .notRunning })
        XCTAssertEqual(state(of: name), .running, "quitting OSMates stops no machine")
    }

    // A spec file's firmware machine on the engine: the person's pause and resume, no Suspend, no window, never under
    // Start.
    @MainActor
    func testActsOnAnEngineMachine() async throws {
        // Async code on the main actor, where a failure must not stop the test (UITestCase).
        continueAfterFailure = true
        launch()
        let work = FileManager.default.temporaryDirectory.appending(
            path: "osmates-ui-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let spec = try await UITestSupport.startFirmwareMachine(UITestSupport.uniqueName("ui-menu-fw"), in: work)
        defer {
            _ = try? UITestSupport.osmates("vm", "stop", "--force", spec.id.description)
            _ = UITestSupport.waitUntil(timeout: 60) { UITestSupport.status(of: spec.name)?.state.isFinal ?? true }
        }
        let name = spec.name
        try UITestSupport.require(
            UITestSupport.waitUntil(timeout: 60) { self.state(of: name) == .running }, "\(name) runs")

        XCTAssertTrue(offers("pause", "Pause", on: name))
        XCTAssertFalse(offers("suspend", "Suspend", on: name))
        XCTAssertFalse(offers("showWindow", "Show Window", on: name))
        choose("pause", "Pause", on: name)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 2) { self.state(of: name) == .paused })
        choose("resume", "Resume", on: name)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 2) { self.state(of: name) == .running })
        XCTAssertFalse(startItem(name).waitForExistence(timeout: 2))
        closeMenu()
    }

    // The status menu takes the keyboard as any menu does (ADR-0111 point 17).
    @MainActor
    func testWorksFromTheKeyboard() throws {
        launch()
        let name = try machine()
        try UITestSupport.osmates("vm", "start", name)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { self.state(of: name) == .running })
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.status(of: name) != nil })

        UITestSupport.openMenuBarExtra(app)
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.rightArrow, modifierFlags: [])
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 2) { self.state(of: name) == .paused })
        let menu = UITestSupport.openMenuBarExtra(app)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertFalse(item("menuBar.showLibrary", title: "Show Library", in: menu).waitForExistence(timeout: 1))
    }

    @MainActor
    func testPassesTheAccessibilityAudit() throws {
        launch()
        let name = try machine()
        try UITestSupport.osmates("vm", "start", name)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { self.state(of: name) == .running })
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.status(of: name) != nil })

        XCTAssertNotNil(openMachine(name))
        try UITestSupport.audit(app)
        closeMenu()
        // VoiceOver reads the item by its name, not by its image's.
        let item = UITestSupport.statusItem(of: app)
        XCTAssertTrue([item.title, item.label].contains("OSMates"), "\(item.title), \(item.label)")
    }

    // The engine saves a Windows machine as soon as it runs. Uptime, not LastBootUpTime, which moves when the clock is
    // set after the resume, and the count of Windows' starts say it resumed (ADR-0064).
    @MainActor
    func testSuspendsAndResumesAWindowsClone() throws {
        let source = ProcessInfo.processInfo.environment["OSMATES_UITEST_WINDOWS_MACHINE"] ?? ""
        try XCTSkipIf(source.isEmpty, "OSMATES_UITEST_WINDOWS_MACHINE names a stopped Windows machine to clone")
        launch()
        let name = UITestSupport.uniqueName("ui-menu-win")
        made.append(name)
        try UITestSupport.osmates("vm", "clone", source, name)
        try UITestSupport.osmates("vm", "start", name, "--wait", "agent")
        let before = try windowsUptime(of: name)
        let starts = try windowsStarts(of: name)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 120) { self.offers("suspend", "Suspend", on: name) })

        let suspending = Date.now
        choose("suspend", "Suspend", on: name)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 120) { self.state(of: name) == .suspended })
        let resume = startItem(name)
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        resume.click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 120) { (try? self.windowsUptime(of: name)) != nil })

        let after = try windowsUptime(of: name)
        let since = Int64(Date.now.timeIntervalSince(suspending) * 1000)
        XCTAssertTrue(after >= before && after - before < since + 30_000, "uptime \(before) ms, then \(after) ms")
        XCTAssertEqual(try windowsStarts(of: name), starts, "Windows did not start again")

        choose("shutDown", "Shut Down", on: name)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 180) { self.state(of: name) == .stopped })
    }

    private func powerShell(_ name: String, _ command: String) throws -> String {
        try UITestSupport.osmates("vm", "exec", name, "--", "powershell.exe", "-NoProfile", "-Command", command)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // PowerShell 5.1 has no TickCount64; a fresh clone is up far less than the 24.9 days TickCount wraps at.
    private func windowsUptime(of name: String) throws -> Int64 {
        let text = try powerShell(name, "[Environment]::TickCount")
        return try XCTUnwrap(Int64(text), "uptime: '\(text)'")
    }

    // Kernel-General 12, one for each start of Windows.
    private func windowsStarts(of name: String) throws -> String {
        try powerShell(
            name,
            "@(Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-Kernel-General';Id=12} "
                + "-ErrorAction SilentlyContinue).Count")
    }
}
