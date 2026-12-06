import AppKit
import ApplicationServices
import Foundation
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import XCTest

// Each main flow by the keyboard alone: Tab and Shift-Tab, the arrows, Space, Return, Escape, the menu
// shortcuts, the menu bar through ⌃F2 for a command with none and the toolbar through ⌃F5. Tab reaches
// every control with Keyboard navigation on, which only the person can turn on; each walk asserts the focus reaches the
// controls its flow needs, read through the Accessibility API. Full Keyboard Access and VoiceOver need manual checks.
final class KeyboardAccessUITests: UITestCase {
    private var app: XCUIApplication!
    private var made: [String] = []
    private var revokesRunner = false

    override func setUp() async throws {
        app = await UITestSupport.application()
        try UITestSupport.require(AXIsProcessTrusted(), UITestSupport.notTrusted)
        let navigates = await UITestSupport.hasKeyboardNavigation
        try UITestSupport.require(navigates, UITestSupport.keyboardNavigationOff)
    }

    override func tearDown() async throws {
        if revokesRunner {
            _ = try? UITestSupport.osmates("agents", "revoke", UITestSupport.runner)
        }
        for name in made.reversed() {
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

    // A folder of the test's own, deleted after it.
    private func folder(_ prefix: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    @MainActor
    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    @MainActor
    private func tab(to identifier: String, backwards: Bool = false, file: StaticString = #filePath, line: UInt = #line)
    {
        let control = element(identifier)
        XCTAssertTrue(control.waitForExistence(timeout: 10), identifier, file: file, line: line)
        UITestSupport.tab(to: control, in: app, backwards: backwards, file: file, line: line)
    }

    @MainActor
    private func toolbar(to identifier: String, file: StaticString = #filePath, line: UInt = #line) {
        let control = element(identifier)
        XCTAssertTrue(control.waitForExistence(timeout: 10), identifier, file: file, line: line)
        UITestSupport.toolbar(to: control, in: app, file: file, line: line)
    }

    // The creator's first step, its list of systems.
    @MainActor
    private var systems: XCUIElement {
        app.sheets.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Choose a System"))
            .firstMatch
    }

    // ⌘N, then the arrows to the system and Return to Continue.
    @MainActor
    private func chooseSystem(_ choice: String) {
        app.typeKey("n", modifierFlags: .command)
        let row = CreatorUITestSupport.element("creator.choice.\(choice)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10), choice)
        UITestSupport.tab(to: systems, in: app)
        UITestSupport.arrow(to: row, in: app)
        app.typeKey(.return, modifierFlags: [])
    }

    // The sidebar takes the focus, then the arrows select the machine.
    @MainActor
    private func selectWithKeyboard(_ name: String) {
        let library = UITestSupport.library(of: app)
        let row = library.row(name)
        XCTAssertTrue(row.waitForExistence(timeout: 10), name)
        let sidebar = library.outlines.firstMatch
        UITestSupport.tab(to: sidebar, in: app)
        UITestSupport.arrow(to: row, in: app)
    }

    // The arrows step the focused stepper, up and else down, and its value changes.
    @MainActor
    private func step(_ stepper: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let before = stepper.value as? String
        app.typeKey(.upArrow, modifierFlags: [])
        if !UITestSupport.waitUntil(timeout: 3, { stepper.value as? String != before }) {
            app.typeKey(.downArrow, modifierFlags: [])
        }
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 5) { stepper.value as? String != before },
            "the arrows step \(before ?? "the value")", file: file, line: line)
    }

    // The creator's CPUs, Memory and Disk, each control in turn: the CPUs' stepper steps, a memory size typed in GB
    // commits as Tab leaves the field, and the size steppers step.
    @MainActor
    private func walkResources(hasDisk: Bool = true) {
        let cpus = CreatorUITestSupport.element("creator.cpus", in: app).steppers.firstMatch
        UITestSupport.tab(to: cpus, in: app)
        step(cpus)

        let memory = CreatorUITestSupport.element("creator.memory", in: app)
        let field = memory.textFields.firstMatch
        let stepper = memory.steppers.firstMatch
        UITestSupport.tab(to: field, in: app)
        app.typeKey("a", modifierFlags: .command)
        app.typeText("3")
        UITestSupport.tab(to: stepper, in: app)
        XCTAssertEqual(UITestSupport.text(of: field), "3 GB", "Tab committed the typed size")
        XCTAssertEqual(stepper.value as? String, "3 GB")
        step(stepper)

        guard hasDisk else { return }
        let disk = CreatorUITestSupport.element("creator.disk", in: app)
        UITestSupport.tab(to: disk.textFields.firstMatch, in: app)
        let diskStepper = disk.steppers.firstMatch
        UITestSupport.tab(to: diskStepper, in: app)
        step(diskStepper)
    }

    // The Welcome window, opened again from Help: Tab reaches the goal tiles and the bar's buttons, the arrows change
    // the goal, Return is Continue, Command-Left Bracket is Back, and Escape is a page's skip (ADR-0236).
    @MainActor
    func testTheWelcomeByKeyboard() throws {
        restoresDefault(UITestSupport.appDomain, WelcomeRecord.goalKey)
        app.launch()
        _ = UITestSupport.library(of: app)
        UITestSupport.chooseWithKeyboard("Help", "Welcome to OSMates", in: app)
        XCTAssertTrue(element("welcome.page.start").waitForExistence(timeout: 10))

        tab(to: "welcome.goal.agents")
        app.typeKey(.upArrow, modifierFlags: [])
        tab(to: "welcome.primary")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(element("welcome.page.service").waitForExistence(timeout: 10), "Return is Continue")
        app.typeKey("[", modifierFlags: .command)
        XCTAssertTrue(element("welcome.page.start").waitForExistence(timeout: 10), "Command-Left Bracket is Back")
        app.typeKey(.return, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(element("welcome.page.machine").waitForExistence(timeout: 10))
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { self.element("welcome.skip").isEnabled })
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { !self.element("welcome.page.machine").exists })
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(element("welcome.window").waitForNonExistence(timeout: 5))
    }

    // Create a Linux machine: ⌘N, the arrows to Debian 13, Return to Continue, the name typed, each resource's control
    // changed by the keyboard, Space on Start when ready, Return to Create.
    @MainActor
    func testCreatesALinuxMachineByKeyboard() throws {
        app.launch()
        _ = UITestSupport.library(of: app)
        let name = UITestSupport.uniqueName()
        made.append(name)
        chooseSystem("debian-13")

        let field = app.textFields["creator.name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        UITestSupport.tab(to: field, in: app)
        field.typeKey("a", modifierFlags: .command)
        field.typeText(name)
        walkResources()
        // The machine stays stopped (ADR-0233).
        tab(to: "creator.startsWhenReady")
        app.typeKey(" ", modifierFlags: [])
        tab(to: "creator.create")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { self.element("creator.create").isEnabled })
        app.typeKey(.return, modifierFlags: [])

        XCTAssertTrue(app.row(name).waitForExistence(timeout: 10))
        XCTAssertTrue(app.sheets.firstMatch.waitForNonExistence(timeout: 10))
    }

    // Create a Windows machine: its ISO through Choose…'s panel by Go to Folder and Return, then the edition, region,
    // keyboard and time zone, the account and its password, the resources, up to Create; Escape leaves the creator
    // before a copy of the test's disc, which has no boot image to install from.
    @MainActor
    func testCreatesAWindowsMachineByKeyboard() throws {
        let iso = try UITestSupport.windowsDisc(
            WindowsMediaSamples.setupWithoutItsBootImage, named: "Win11_keys.iso", in: folder("keys-windows"))
        app.launch()
        _ = UITestSupport.library(of: app)
        chooseSystem("windows")

        let name = app.textFields["creator.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        UITestSupport.tab(to: name, in: app)
        app.typeText(UITestSupport.uniqueName())
        tab(to: "creator.chooseFile")
        app.typeKey(" ", modifierFlags: [])
        try UITestSupport.choose(iso, in: app, byKeyboard: true)
        XCTAssertTrue(CreatorUITestSupport.element("creator.fileInfo", in: app).waitForExistence(timeout: 30))

        for control in ["creator.edition", "creator.region", "creator.keyboard", "creator.timeZone", "creator.user"] {
            tab(to: control)
        }
        for control in ["creator.password", "creator.confirmation"] {
            tab(to: control)
            app.typeText("Keyboard-walk-1")
        }
        walkResources()
        tab(to: "creator.create")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { self.element("creator.create").isEnabled })
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.sheets.firstMatch.waitForNonExistence(timeout: 5))
    }

    // Create a macOS machine: the name, the account and its password, Remote Login, the Mac's language, region, time
    // zone and keyboard, each resource's control, up to Create; Escape leaves it before the download.
    @MainActor
    func testReachesTheMacOSFormByKeyboard() throws {
        app.launch()
        _ = UITestSupport.library(of: app)
        chooseSystem("macos")

        let name = app.textFields["creator.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        UITestSupport.tab(to: name, in: app)
        name.typeKey("a", modifierFlags: .command)
        app.typeText(UITestSupport.uniqueName())
        tab(to: "creator.user")
        for control in ["creator.password", "creator.confirmation"] {
            tab(to: control)
            app.typeText("Keyboard-walk-1")
        }
        for control in [
            "creator.remoteLogin", "creator.macLanguage", "creator.macRegion", "creator.macTimeZone",
            "creator.macKeyboard",
        ] {
            tab(to: control)
        }
        walkResources()
        tab(to: "creator.create")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { self.element("creator.create").isEnabled })
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.sheets.firstMatch.waitForNonExistence(timeout: 5))
    }

    // Import, or open an ISO or IPSW: ⌘O, the file by Go to Folder and Return, and the creator opens at the Windows
    // form with the ISO read; Escape leaves it.
    @MainActor
    func testOpensAnISOByKeyboard() throws {
        let iso = try UITestSupport.windowsDisc(
            WindowsMediaSamples.setupWithoutItsBootImage, named: "Win11_open.iso", in: folder("keys-open"))
        app.launch()
        _ = UITestSupport.library(of: app)
        app.typeKey("o", modifierFlags: .command)
        try UITestSupport.choose(iso, in: app, byKeyboard: true)

        XCTAssertTrue(CreatorUITestSupport.element("creator.fileInfo", in: app).waitForExistence(timeout: 30))
        XCTAssertTrue(app.sheets.firstMatch.staticTexts["Windows 11 for Arm from an ISO File"].exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.sheets.firstMatch.waitForNonExistence(timeout: 5))
    }

    // Open a machine: the arrows select it in the sidebar, and Return runs its primary action, Start, whose window
    // shows.
    @MainActor
    func testReturnOpensTheSelectedMachine() throws {
        app.launch()
        let name = try machine()
        selectWithKeyboard(name)

        app.typeKey(.return, modifierFlags: [])

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 120) { UITestSupport.status(of: name)?.state == .running })
    }

    // Change its settings: ⌥⌘, opens “name Settings”, Tab reaches the CPUs, the up arrow adds one, ⌘W closes it.
    @MainActor
    func testChangesASettingByKeyboard() throws {
        app.launch()
        let name = try machine()
        selectWithKeyboard(name)

        app.typeKey(",", modifierFlags: [.command, .option])
        let window = UITestSupport.machineSettingsWindow(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let before = try XCTUnwrap(MachineSettingsUITestSupport.configuration(of: name)?.cpuCount)
        let processors = MachineSettingsUITestSupport.element("settings.processors", in: window).steppers.firstMatch
        XCTAssertTrue(processors.waitForExistence(timeout: 5))
        UITestSupport.tab(to: processors, in: app)
        app.typeKey(.upArrow, modifierFlags: [])

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? MachineSettingsUITestSupport.configuration(of: name))??.cpuCount == before + 1
            })
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(window.waitForNonExistence(timeout: 5))
    }

    // Snapshots: ⌘2, Machine > Take Snapshot… through the menu bar, its name typed and Return; then the table by Tab,
    // Return to rename and Escape to keep the name.
    @MainActor
    func testTakesAndRenamesASnapshotByKeyboard() throws {
        app.launch()
        let name = try machine()
        selectWithKeyboard(name)
        app.typeKey("2", modifierFlags: .command)
        let table = app.tables["snapshots.list"]
        XCTAssertTrue(table.waitForExistence(timeout: 10))

        UITestSupport.chooseWithKeyboard("Machine", "Take Snapshot…", in: app)
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        let field = sheet.textFields.firstMatch
        UITestSupport.tab(to: field, in: app)
        field.typeText("by keyboard")
        tab(to: "takeSnapshot.take")
        app.typeKey(.return, modifierFlags: [])
        let row = SnapshotsUITestSupport.row("by keyboard", in: table)
        XCTAssertTrue(row.waitForExistence(timeout: 60))

        UITestSupport.tab(to: table, in: app)
        UITestSupport.arrow(to: row, in: app)
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.sheets.textFields["renameSnapshot.name"].waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.sheets.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertEqual(SnapshotsUITestSupport.names(of: name), ["by keyboard"])
    }

    // A running machine's "clean", "warm" and "paused", with the inspector shown: Space on "warm" shows Quick Look and
    // closes it; the inspector's Keep by Space keeps "clean"; the Delete key and the toolbar's Revert… each ask, and
    // Escape is Cancel.
    @MainActor
    func testPreviewsKeepsDeletesAndRevertsASnapshotByKeyboard() throws {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try SnapshotsUITestSupport.machineWithSnapshots(name)
        app.launchArguments += ["-\(LibraryNavigation.inspectorKey)", "YES"]
        app.launch()
        app.activate()
        selectWithKeyboard(name)
        app.typeKey("2", modifierFlags: .command)
        let table = app.tables["snapshots.list"]
        XCTAssertTrue(table.waitForExistence(timeout: 10))
        let warm = SnapshotsUITestSupport.row("warm", in: table)
        let clean = SnapshotsUITestSupport.row("clean", in: table)
        XCTAssertTrue(warm.waitForExistence(timeout: 10))

        UITestSupport.tab(to: table, in: app)
        UITestSupport.arrow(to: warm, in: app)
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(app.windows["warm.png"].waitForExistence(timeout: 10), "Space shows Quick Look")
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(app.windows["warm.png"].waitForNonExistence(timeout: 10), "Space closes it")

        UITestSupport.tab(to: table, in: app)
        UITestSupport.arrow(to: clean, in: app)
        tab(to: "snapshots.keep")
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? SnapshotsUITestSupport.snapshots(of: name))?.first { $0.record.name == "clean" }?.record.isKept
                    == true
            }, "Space on Keep kept “clean”")

        UITestSupport.tab(to: table, in: app, backwards: true)
        XCTAssertTrue(clean.isSelected)
        app.typeKey(.delete, modifierFlags: [])
        let question = app.sheets.firstMatch
        XCTAssertTrue(question.staticTexts["Delete “clean”?"].waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(question.waitForNonExistence(timeout: 5))

        toolbar(to: "snapshots.revert")
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(question.staticTexts["Revert “\(name)” to “clean”?"].waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(question.waitForNonExistence(timeout: 5))

        XCTAssertEqual(Set(SnapshotsUITestSupport.names(of: name)), ["clean", "warm", "paused"])
        XCTAssertEqual(UITestSupport.status(of: name)?.state, .running)
    }

    // Let an agent use a machine, watch, take back control. The welcome's Connect an Agent… opens Settings > Agents,
    // where Space opens an app's Connect… and Return connects it; the agent's question takes the focus, Return allows
    // nothing and Space on Allow allows; the agent's input brings the machine window's control row, and Machine > Take
    // Control and End Agent Session through ⌃F2 take the machine back.
    @MainActor
    func testLetsAnAgentUseAMachineAndTakesItBackByKeyboard() throws {
        let home = try folder("keys-agent-home")
        try FileManager.default.createDirectory(at: home.appending(path: ".cursor"), withIntermediateDirectories: true)
        app.launchArguments += ["-TestClientHome", home.path(percentEncoded: false)]
        app.launch()
        _ = UITestSupport.library(of: app)

        SettingsUITestSupport.open("Agents", in: app)
        XCTAssertTrue(element("agents.apps").waitForExistence(timeout: 10), "Settings > Agents")
        tab(to: "agents.apps.cursor.connect")
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(element("agents.connect.adds").waitForExistence(timeout: 10))
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.element("agents.connect.apply").isEnabled })
        app.typeKey(.return, modifierFlags: [])
        let mcp = home.appending(path: ".cursor/mcp.json").path(percentEncoded: false)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { FileManager.default.fileExists(atPath: mcp) })
        XCTAssertTrue(element("agents.connect.sheet").waitForNonExistence(timeout: 10))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(element("agents.apps").waitForNonExistence(timeout: 5))

        let allowed = try machine(display: true)
        try UITestSupport.osmates("vm", "start", allowed, "--wait", "agent")
        let other = try machine()
        revokesRunner = true
        let session = try UITestSupport.mcpSession(on: allowed)
        addTeardownBlock { @MainActor in session.end() }
        let call = try session.start("vm_info", ["vm": other])
        let question = UITestSupport.questionWindow(of: app)
        XCTAssertTrue(question.waitForExistence(timeout: 20))
        tab(to: "question.duration")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(question.exists, "Return allows nothing")
        tab(to: "question.allow")
        app.typeKey(" ", modifierFlags: [])
        XCTAssertFalse(try session.reply(to: call, of: "vm_info").isError)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !question.exists })

        try session.call("input_actions", ["vm": allowed, "actions": [["action": "mouse_move", "x": 10, "y": 10]]])
        let worker = XCUIApplication(url: MachineWindowUITestCase.workerApp)
        let window = UITestSupport.machineWindow(allowed, of: worker)
        XCTAssertTrue(window.waitForExistence(timeout: 30), "\(allowed)'s window")
        let accessory = window.descendants(matching: .any)["control.accessory"]
        XCTAssertTrue(accessory.waitForExistence(timeout: 10), "the window says the agent uses the machine")
        worker.activate()
        UITestSupport.chooseWithKeyboard("Machine", "Take Control", in: worker)
        XCTAssertTrue(
            window.descendants(matching: .any)["control.resume"].waitForExistence(timeout: 10), "the agent waits")
        UITestSupport.chooseWithKeyboard("Machine", "End Agent Session", in: worker)
        XCTAssertTrue(accessory.waitForNonExistence(timeout: 10), "the session ended")
    }

    // Review what an agent did, over the Debug build's trail of 30 calls: the arrows to Activity in the sidebar; the
    // toolbar's Range, Problems Only by Space, then Machine and From each by Space, its choice typed and Return; ⌘F and
    // the search; the arrows to an agent's refused call, whose inspector's Show This Session and Copy Records take
    // Space, then the toolbar's All Sessions.
    @MainActor
    func testReviewsActivityByKeyboard() throws {
        let trail = try folder("keys-activity").appending(path: "trail")
        app.launchArguments += ["-TestActivityTrail", trail.path, "-TestActivityRows", "30"]
        app.launch()
        let library = UITestSupport.library(of: app)
        UITestSupport.tab(to: library.outlines.firstMatch, in: app)
        UITestSupport.arrow(to: UITestSupport.sidebarRow("activity", in: app), in: app)
        let table = UITestSupport.activityTable(of: app, timeout: 30)

        toolbar(to: "agents.activity.range")
        toolbar(to: "agents.activity.problems")
        app.typeKey(" ", modifierFlags: [])
        XCTAssertEqual(element("agents.activity.problems").value as? Int, 1)
        // The trail's refused calls: 9 on fixture-a by an agent's session, 19 on fixture-b by a command, 29 on
        // fixture-c by the person in OSMates.
        let agent = table.tableRows.matching(NSPredicate(format: "label CONTAINS %@", "claude-code")).firstMatch
        let command = table.tableRows.matching(NSPredicate(format: "label CONTAINS %@", "codex, on the command line"))
            .firstMatch
        let yours = table.tableRows.matching(NSPredicate(format: "label CONTAINS %@", "You, in OSMates")).firstMatch
        XCTAssertTrue(agent.waitForExistence(timeout: 20))
        XCTAssertTrue(command.waitForExistence(timeout: 10))

        let machine = UITestSupport.activityMachine(in: library)
        UITestSupport.toolbar(to: machine, in: app)
        UITestSupport.chooseInMenu("fixture-b", of: machine, in: app)
        XCTAssertTrue(agent.waitForNonExistence(timeout: 10), "another machine's call goes")
        XCTAssertTrue(command.exists)
        UITestSupport.chooseInMenu("All Machines", of: machine, in: app)
        XCTAssertTrue(agent.waitForExistence(timeout: 10))

        let from = UITestSupport.activityFrom(in: library)
        UITestSupport.toolbar(to: from, in: app)
        UITestSupport.chooseInMenu("You", of: from, in: app)
        XCTAssertTrue(yours.waitForExistence(timeout: 10))
        XCTAssertTrue(agent.waitForNonExistence(timeout: 10), "an agent's call goes")
        XCTAssertFalse(command.exists)
        UITestSupport.chooseInMenu("Everyone", of: from, in: app)
        XCTAssertTrue(agent.waitForExistence(timeout: 10))

        app.typeKey("f", modifierFlags: .command)
        let search = library.searchFields.firstMatch
        XCTAssertTrue(UITestSupport.hasFocus(search, in: app), "⌘F goes to the search")
        app.typeText("refused")
        XCTAssertTrue(command.waitForExistence(timeout: 10))

        UITestSupport.tab(to: table, in: app)
        UITestSupport.arrow(to: agent, in: app)
        XCTAssertTrue(element("agents.activity.inspector").waitForExistence(timeout: 10))
        tab(to: "agents.activity.showSession")
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(element("agents.activity.allSessions").waitForExistence(timeout: 10))
        XCTAssertTrue(command.waitForNonExistence(timeout: 10), "another session's call goes")

        UITestSupport.holdPasteboard()
        NSPasteboard.general.clearContents()
        tab(to: "agents.activity.copyRecords")
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 5) { NSPasteboard.general.string(forType: .string)?.isEmpty == false },
            "Copy Records wrote the call's lines")

        toolbar(to: "agents.activity.allSessions")
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(element("agents.activity.allSessions").waitForNonExistence(timeout: 10))
        XCTAssertTrue(command.waitForExistence(timeout: 10), "every session's calls again")
    }

    // A recorded session's program run: ⌘F finds it, the arrows select it, and the inspector's Show in Recording by
    // Space opens Recordings at the call's step.
    @MainActor
    func testShowsACallInItsRecordingByKeyboard() throws {
        let name = try machine()
        revokesRunner = true
        try UITestSupport.record(on: name)
        app.launch()
        let library = UITestSupport.library(of: app)
        UITestSupport.tab(to: library.outlines.firstMatch, in: app)
        UITestSupport.arrow(to: UITestSupport.sidebarRow("activity", in: app), in: app)
        let table = UITestSupport.activityTable(of: app, timeout: 30)
        app.typeKey("f", modifierFlags: .command)
        XCTAssertTrue(UITestSupport.hasFocus(library.searchFields.firstMatch, in: app), "⌘F goes to the search")
        app.typeText("vm_exec \(name)")
        let call = table.tableRows.matching(
            NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", AgentRecordingsUITests.exec, name)
        ).firstMatch
        XCTAssertTrue(call.waitForExistence(timeout: 20))

        UITestSupport.tab(to: table, in: app)
        UITestSupport.arrow(to: call, in: app)
        tab(to: "agents.activity.showInRecording")
        app.typeKey(" ", modifierFlags: [])

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { UITestSupport.sidebarRow("recordings", in: self.app).isSelected })
        let steps = app.outlines["agents.recording.steps"]
        XCTAssertTrue(steps.waitForExistence(timeout: 20))
        let selected = steps.outlineRows.matching(NSPredicate(format: "isSelected == true")).firstMatch
        XCTAssertTrue(selected.waitForExistence(timeout: 10))
        XCTAssertTrue(selected.staticTexts[AgentRecordingsUITests.exec].exists, "the call's step is selected")
    }

    // Update: Tab reaches each row's choice and Finish Update; Escape is Later, and the pending view's Finish Update…
    // takes Space to bring the sheet back.
    @MainActor
    func testFinishesAnUpdateByKeyboard() throws {
        let plan = try folder("update-keys").appending(path: "plan.json")
        try Data(UpdateSheetUITests.plan.utf8).write(to: plan)
        app.launchArguments += ["-TestUpdatePlan", plan.path]
        app.launch()
        XCTAssertTrue(element("update.sheet").waitForExistence(timeout: 20))

        for control in [
            "update.choice.\(UpdateSheetUITests.machine)", "update.choice.\(UpdateSheetUITests.job)", "update.finish",
        ] {
            tab(to: control)
        }
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(element("update.pending").waitForExistence(timeout: 10))
        tab(to: "update.finishLater")
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(element("update.sheet").waitForExistence(timeout: 10))
    }

    // Diagnostics, over the anonymized reports DiagnosticsUITests uses: Help > Collect Diagnostics… through the menu
    // bar, Tab through its choices to Save…, Space, the save panel by Go to Folder and Return, then Show in Finder
    // reached and Escape for Done.
    @MainActor
    func testSavesDiagnosticsByKeyboard() throws {
        let folder = try folder("keys-diagnostics")
        try DiagnosticsUITests.copyFixtures(to: folder.appending(path: "reports"))
        app.launchEnvironment[DiagnosticsUITests.variable] = folder.appending(path: "reports").path
        app.launch()
        _ = UITestSupport.library(of: app)
        UITestSupport.chooseWithKeyboard("Help", "Collect Diagnostics…", in: app)
        XCTAssertTrue(element("diagnostics.sheet").waitForExistence(timeout: 20))
        XCTAssertTrue(element("diagnostics.part.logs").waitForExistence(timeout: 20))

        for control in [
            "diagnostics.machine", "diagnostics.window", "diagnostics.part.logs", "diagnostics.hidePersonalDetails",
            "diagnostics.save",
        ] {
            tab(to: control)
        }
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { self.element("diagnostics.save").isEnabled })
        app.typeKey(" ", modifierFlags: [])
        let archive = folder.appending(path: "diagnostics.zip")
        try UITestSupport.save(as: archive, in: app, byKeyboard: true)
        XCTAssertTrue(element("diagnostics.saved").waitForExistence(timeout: 240))
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path(percentEncoded: false)))
        tab(to: "diagnostics.showInFinder")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(element("diagnostics.sheet").waitForNonExistence(timeout: 5))
    }
}
