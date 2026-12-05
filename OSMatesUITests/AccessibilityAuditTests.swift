import Foundation
import OSMatesDomain
import OSMatesPresentation
import XCTest

// Every window and sheet of the app through performAccessibilityAudit, which UITestSupport.audit reads without what a
// plain SwiftUI app shows too (ADR-0047 point 16). Each test makes the machines it needs and deletes them, and asserts
// each control that opens a sheet, so that no audit is passed over; the machine's own window is audited by
// MachineWindowAccessibilityAuditTests.
final class AccessibilityAuditTests: UITestCase {
    private var app: XCUIApplication!
    private var made: [String] = []
    private var revokesRunner = false

    override func setUp() async throws {
        app = await UITestSupport.application()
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

    @MainActor
    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    @MainActor
    private func select(_ name: String, in library: XCUIElement) {
        let row = library.row(name)
        XCTAssertTrue(row.waitForExistence(timeout: 10), name)
        row.click()
    }

    // The library's machine views, its Info inspector shown and hidden, and each Agents destination.
    @MainActor
    func testTheLibraryInEachDestination() throws {
        app.launch()
        let name = try machine()
        try UITestSupport.osmates("snapshot", "create", name, "--name", "clean")
        let library = UITestSupport.library(of: app)
        select(name, in: library)

        _ = MachineOverviewUITestSupport.inspectorSystem(in: app)
        try UITestSupport.audit(app, window: library, surface: "Overview with the Info inspector")
        app.buttons["toolbar.inspector"].click()
        XCTAssertTrue(element("info.system").waitForNonExistence(timeout: 5))
        try UITestSupport.audit(app, window: library, surface: "Overview")
        UITestSupport.reveal(element("overview.discs"), in: library)
        try UITestSupport.audit(app, window: library, surface: "Overview, its last section")

        app.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(app.tables["snapshots.list"].waitForExistence(timeout: 10))
        try UITestSupport.audit(app, window: library, surface: "Snapshots")

        for destination in ["permissions", "activity", "recordings"] {
            UITestSupport.sidebarRow(destination, in: app).click()
            XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { library.title != name }, destination)
            try UITestSupport.audit(app, window: library, surface: destination)
        }
    }

    // A machine that runs from a spec file is listed under Not in Library while it runs.
    @MainActor
    func testTheLibraryWithAMachineNotInTheLibrary() async throws {
        continueAfterFailure = true
        let name = UITestSupport.uniqueName("uispec")
        let work = FileManager.default.temporaryDirectory.appending(
            path: "osmates-ui-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let spec = try await UITestSupport.startFirmwareMachine(name, in: work)
        defer { _ = try? UITestSupport.osmates("vm", "stop", spec.id.description, "--force") }
        app.launch()
        let library = UITestSupport.library(of: app)
        let row = library.row(name)
        try UITestSupport.require(row.waitForExistence(timeout: 30), "\(name) under Not in Library")
        row.click()

        try UITestSupport.audit(app, window: library, surface: "a machine not in the library")
    }

    // A clone deleted once it stops is listed under Temporary, with its Overview and Info inspector.
    @MainActor
    func testTheLibraryWithATemporaryMachine() throws {
        let source = try machine()
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.osmates("vm", "clone", source, name, "--ephemeral")
        XCTAssertEqual(try MachineSettingsUITestSupport.configuration(of: name)?.isEphemeral, true)
        app.launch()
        let library = UITestSupport.library(of: app)
        XCTAssertTrue(library.staticTexts["Temporary"].waitForExistence(timeout: 10), "the sidebar's section")
        select(name, in: library)

        _ = MachineOverviewUITestSupport.inspectorSystem(in: app)
        try UITestSupport.audit(app, window: library, surface: "a temporary machine with the Info inspector")
        app.buttons["toolbar.inspector"].click()
        XCTAssertTrue(element("info.system").waitForNonExistence(timeout: 5))
        try UITestSupport.audit(app, window: library, surface: "a temporary machine's Overview")
    }

    // This Mac paired with itself through a Debug helper that dials with a second identity (ADR-0151 point 4): Pair a
    // Mac…'s sheet while it waits, then the Mac it reaches under Remote Macs. Runs only while This Network is off and
    // no Mac is paired, and puts both back.
    @MainActor
    func testPairAMacAndARemoteMac() throws {
        let status = try UITestSupport.osmates("remote", "status")
        try XCTSkipIf(status.contains("This Network is on"), "This Network is on")
        let paired = try RemoteUITestSupport.pairedNames()
        try XCTSkipIf(!(paired.paired + paired.reached).isEmpty, "a Mac is paired")
        let helper = "com.osmates.OSMates.Remote"
        restoresDefault(helper, "OSMATES_REMOTE_TEST_OUTGOING_IDENTITY")
        restoresDefault(helper, "OSMATES_REMOTE_TEST_OUTGOING_NAME")
        for (key, value) in [
            ("OSMATES_REMOTE_TEST_OUTGOING_IDENTITY", "OSMates device (UI test)"),
            ("OSMATES_REMOTE_TEST_OUTGOING_NAME", "OSMates UI test"),
        ] {
            try UITestSupport.run(URL(filePath: "/usr/bin/defaults"), ["write", helper, key, value])
        }
        addTeardownBlock {
            _ = try? UITestSupport.osmates("remote", "unpair", "OSMates UI test")
            if let reached = try? RemoteUITestSupport.pairedNames().reached.first {
                _ = try? UITestSupport.osmates("remote", "unpair", reached)
            }
            _ = try? UITestSupport.osmates("remote", "set", "network", "off")
        }
        try UITestSupport.osmates("remote", "set", "network", "on")
        app.launch()
        _ = UITestSupport.library(of: app)

        let settings = SettingsUITestSupport.open("Remote", in: app)
        let pair = SettingsUITestSupport.element("settings.remote.pair", in: app)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { pair.isEnabled }, "Pair a Mac… waits for This Network")
        SettingsUITestSupport.click("settings.remote.pair", in: app)
        XCTAssertTrue(element("pairing.waiting").waitForExistence(timeout: 10))
        try UITestSupport.audit(app, window: settings, surface: "Pair a Mac")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(element("pairing.sheet").waitForNonExistence(timeout: 10))

        let mac = try UITestSupport.pairWithItself(app, in: self)
        let library = UITestSupport.library(of: app)
        let row = library.outlines.firstMatch.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.remoteMac.")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 30), "\(mac) under Remote Macs")
        row.click()
        XCTAssertTrue(element("library.remoteMacDetail").waitForExistence(timeout: 10))
        try UITestSupport.audit(app, window: library, surface: "a remote Mac")
    }

    // The library's sheets: Take Snapshot, Rename and the grant editor.
    @MainActor
    func testTheLibrarysSheets() throws {
        app.launch()
        let name = try machine()
        try UITestSupport.osmates("snapshot", "create", name, "--name", "clean")
        let library = UITestSupport.library(of: app)
        select(name, in: library)
        app.typeKey("2", modifierFlags: .command)
        let table = app.tables["snapshots.list"]
        XCTAssertTrue(table.waitForExistence(timeout: 10))

        app.buttons["snapshots.take"].click()
        XCTAssertTrue(app.sheets.buttons["takeSnapshot.take"].waitForExistence(timeout: 5))
        try UITestSupport.audit(app, window: library, surface: "Take Snapshot")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.sheets.firstMatch.waitForNonExistence(timeout: 5))

        SnapshotsUITestSupport.row("clean", in: table).click()
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.sheets.textFields["renameSnapshot.name"].waitForExistence(timeout: 5))
        try UITestSupport.audit(app, window: library, surface: "Rename")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.sheets.firstMatch.waitForNonExistence(timeout: 5))

        let permissions = UITestSupport.openAgents(app, section: "permissions")
        permissions.buttons["agents.permissions.allow"].click()
        XCTAssertTrue(element("grant.sheet").waitForExistence(timeout: 10))
        try UITestSupport.audit(app, window: library, surface: "the grant editor")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(element("grant.sheet").waitForNonExistence(timeout: 5))
    }

    // Each step of the creator a file does not open: the systems, then a Linux and a macOS form, top and bottom.
    @MainActor
    func testTheCreatorsSteps() throws {
        app.launch()
        CreatorUITestSupport.open(app)
        let sheet = app.sheets.firstMatch
        try UITestSupport.audit(app, surface: "the creator's systems")

        for choice in ["debian-13", "macos"] {
            CreatorUITestSupport.choose(choice, in: app)
            try UITestSupport.audit(app, surface: "the creator's \(choice) form")
            let last = CreatorUITestSupport.element("creator.disk", in: app)
            XCTAssertTrue(last.waitForExistence(timeout: 5), "\(choice): the form's Disk, without an import")
            UITestSupport.reveal(last, in: sheet)
            try UITestSupport.audit(app, surface: "the creator's \(choice) form, its last section")
            app.buttons["creator.previous"].click()
            XCTAssertTrue(
                CreatorUITestSupport.element("creator.choice.\(choice)", in: app).waitForExistence(timeout: 5))
        }
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
    }

    // Each pane of a Debian machine's Settings window, stopped; a Linux machine on Virtualization.framework has no
    // Sound pane (ADR-0144), and one without a display no Display pane (ADR-0219). Allowed Destinations Only brings Add
    // Destination, empty and with a destination it can't read, and Shared Network brings New Network.
    @MainActor
    func testMachineSettingsInEachPane() throws {
        app.launch()
        let name = try machine()
        let window = MachineSettingsUITestSupport.open(name, in: app)
        for pane in ["Hardware", "Storage", "Power", "Network", "Sharing", "Snapshots", "Agents"] {
            let row = window.pane(pane)
            XCTAssertTrue(row.waitForExistence(timeout: 5), pane)
            row.click()
            try UITestSupport.audit(app, window: window, surface: "Machine Settings > \(pane)")
        }
        XCTAssertFalse(window.pane("Sound").exists)
        XCTAssertFalse(window.pane("Display").exists)

        window.pane("Network").click()
        let allowlist = window.radioButtons["Allowed Destinations Only"]
        XCTAssertTrue(allowlist.waitForExistence(timeout: 10))
        MachineSettingsUITestSupport.click(allowlist, in: window)
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? MachineSettingsUITestSupport.egress(of: name))?.policy.mode == .allowlist
            })
        MachineSettingsUITestSupport.click(window.buttons["Add Destination"], in: window)
        let destination = app.sheets.textFields["settings.egress.destination"]
        XCTAssertTrue(destination.waitForExistence(timeout: 5), "Add Destination")
        try UITestSupport.audit(app, window: window, surface: "Add Destination")
        destination.typeText("example.com:99999")
        XCTAssertTrue(element("settings.egress.destinationProblem").waitForExistence(timeout: 5))
        try UITestSupport.audit(app, window: window, surface: "Add Destination with a destination it can't read")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(destination.waitForNonExistence(timeout: 5))
        XCTAssertTrue(try MachineSettingsUITestSupport.egress(of: name).policy.rules.isEmpty, "Escape added nothing")

        let shared = window.radioButtons["Shared Network"]
        XCTAssertTrue(shared.waitForExistence(timeout: 5))
        MachineSettingsUITestSupport.click(shared, in: window)
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                NetworkChoice((try? MachineSettingsUITestSupport.configuration(of: name))??.network).network?.mode
                    == .shared
            })
        let new = MachineSettingsUITestSupport.element("settings.network.new", in: window)
        XCTAssertTrue(new.waitForExistence(timeout: 10), "New Network… beside a shared network")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { new.isEnabled })
        MachineSettingsUITestSupport.click(new, in: window)
        XCTAssertTrue(window.sheets.firstMatch.waitForExistence(timeout: 5))
        try UITestSupport.audit(app, window: window, surface: "New Network")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(window.sheets.firstMatch.waitForNonExistence(timeout: 5))
    }

    // The Sound pane, on a clone of the stopped macOS or Windows machine the run names, muted and without the
    // microphone.
    @MainActor
    func testMachineSettingsSoundPane() throws {
        let environment = ProcessInfo.processInfo.environment
        let variable =
            ["OSMATES_UITEST_MACOS_MACHINE", "OSMATES_UITEST_WINDOWS_MACHINE"].first {
                !(environment[$0] ?? "").isEmpty
            } ?? "OSMATES_UITEST_MACOS_MACHINE"
        let name = UITestSupport.uniqueName()
        made.append(name)
        try MachineSettingsUITestSupport.clone(variable, "a stopped macOS or Windows machine to clone", as: name)
        app.launch()
        let window = MachineSettingsUITestSupport.open(name, in: app)
        let sound = window.pane("Sound")
        XCTAssertTrue(sound.waitForExistence(timeout: 5), "a macOS or Windows machine has sound")
        sound.click()
        XCTAssertTrue(MachineSettingsUITestSupport.element("settings.mute", in: window).waitForExistence(timeout: 5))
        try UITestSupport.audit(app, window: window, surface: "Machine Settings > Sound")
    }

    // Each pane of the app's Settings, and the sheets that open without another Mac or a change: Show Reports, New
    // Token, Connect to a Mac and an agent app's Connect, over a home of the test's own that `-TestClientHome` gives
    // a Debug app, with Cursor's folder in it.
    @MainActor
    func testSettingsInEachPane() throws {
        let home = FileManager.default.temporaryDirectory.appending(
            path: "osmates-audit-home-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home.appending(path: ".cursor"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        app.launchArguments += ["-TestClientHome", home.path(percentEncoded: false)]
        app.launch()
        _ = UITestSupport.library(of: app)
        for pane in SettingsUITestSupport.panes {
            let window = SettingsUITestSupport.open(pane, in: app)
            try UITestSupport.audit(app, window: window, surface: "Settings > \(pane)")
        }

        SettingsUITestSupport.open("Privacy", in: app)
        SettingsUITestSupport.click("settings.reports.show", in: app)
        XCTAssertTrue(element("reports.sheet").waitForExistence(timeout: 10))
        try UITestSupport.audit(app, window: SettingsUITestSupport.window(of: app), surface: "Show Reports")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(element("reports.sheet").waitForNonExistence(timeout: 5))

        SettingsUITestSupport.open("Remote", in: app)
        SettingsUITestSupport.click("settings.remote.newToken", in: app)
        XCTAssertTrue(element("settings.remote.tokenSheet").waitForExistence(timeout: 10))
        try UITestSupport.audit(app, window: SettingsUITestSupport.window(of: app), surface: "New Token")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(element("settings.remote.tokenSheet").waitForNonExistence(timeout: 5))
        let connect = element("settings.remote.connect")
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { connect.isEnabled }, "Connect to a Mac… once the pane has its state")
        SettingsUITestSupport.click("settings.remote.connect", in: app)
        XCTAssertTrue(element("connect.sheet").waitForExistence(timeout: 10))
        try UITestSupport.audit(app, window: SettingsUITestSupport.window(of: app), surface: "Connect to a Mac")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(element("connect.sheet").waitForNonExistence(timeout: 5))

        SettingsUITestSupport.open("Agents", in: app)
        XCTAssertTrue(element("agents.apps").waitForExistence(timeout: 10))
        let cursor = element("agents.apps.cursor.connect")
        XCTAssertTrue(cursor.waitForExistence(timeout: 10), "Cursor, whose folder the test's home holds")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { cursor.isEnabled })
        SettingsUITestSupport.click("agents.apps.cursor.connect", in: app)
        XCTAssertTrue(element("agents.connect.sheet").waitForExistence(timeout: 10))
        try UITestSupport.audit(app, window: SettingsUITestSupport.window(of: app), surface: "Connect an agent app")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(element("agents.connect.sheet").waitForNonExistence(timeout: 5))
    }

    // An agent allowed on one machine asks about another; the window waits until Escape, which is Don't Allow.
    @MainActor
    func testTheAgentQuestionWindow() throws {
        app.launch()
        let allowed = try machine()
        let other = try machine()
        revokesRunner = true
        let session = try UITestSupport.mcpSession(on: allowed)
        addTeardownBlock { @MainActor in session.end() }
        let call = try session.start("vm_info", ["vm": other])
        let question = UITestSupport.questionWindow(of: app)
        XCTAssertTrue(question.waitForExistence(timeout: 20), "OSMates is active: the window opens itself")

        try UITestSupport.audit(app, window: question, surface: "the Agent Question window")
        question.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(try session.reply(to: call, of: "vm_info").isError)
    }

    // Help's windows and sheets: the Welcome window, Collect Diagnostics and Acknowledgments, then About.
    @MainActor
    func testWelcomeDiagnosticsAcknowledgmentsAndAbout() throws {
        app.launch()
        let library = UITestSupport.library(of: app)

        UITestSupport.choose("Help", "Welcome to OSMates", in: app)
        let welcome = app.windows.containing(.any, identifier: "welcome.window").firstMatch
        XCTAssertTrue(element("welcome.page.start").waitForExistence(timeout: 10))
        try UITestSupport.audit(app, window: welcome, surface: "Welcome")
        welcome.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(welcome.waitForNonExistence(timeout: 5))

        UITestSupport.choose("Help", "Collect Diagnostics…", in: app)
        XCTAssertTrue(element("diagnostics.sheet").waitForExistence(timeout: 20))
        XCTAssertTrue(element("diagnostics.part.logs").waitForExistence(timeout: 20))
        try UITestSupport.audit(app, window: library, surface: "Collect Diagnostics")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(element("diagnostics.sheet").waitForNonExistence(timeout: 5))

        UITestSupport.choose("Help", "Acknowledgments", in: app)
        let acknowledgments = app.windows.containing(.any, identifier: "acknowledgments.list").firstMatch
        XCTAssertTrue(acknowledgments.waitForExistence(timeout: 10))
        try UITestSupport.audit(app, window: acknowledgments, surface: "Acknowledgments")
        app.typeKey("w", modifierFlags: .command)

        app.menuBars.menuBarItems.element(boundBy: 1).click()
        app.menuBars.menuItems["About OSMates"].click()
        let about = app.windows.containing(UITestSupport.texts("==", try UITestSupport.aboutVersion())).firstMatch
        XCTAssertTrue(about.waitForExistence(timeout: 5))
        try UITestSupport.audit(app, window: about, surface: "About")
        app.typeKey("w", modifierFlags: .command)
    }

    // Finish Updating and the library's pending view, over the Debug build's TestUpdatePlan (UpdateSheetUITests).
    @MainActor
    func testFinishUpdatingAndThePendingView() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "update-audit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let plan = folder.appending(path: "plan.json")
        try Data(UpdateSheetUITests.plan.utf8).write(to: plan)
        app.launchArguments += ["-TestUpdatePlan", plan.path]
        app.launch()
        let library = UITestSupport.library(of: app)

        XCTAssertTrue(element("update.sheet").waitForExistence(timeout: 20))
        try UITestSupport.audit(app, window: library, surface: "Finish Updating")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(element("update.pending").waitForExistence(timeout: 10))
        try UITestSupport.audit(app, window: library, surface: "the update's pending view")
    }

    // The menu bar extra is a menu, with no window of its own; its menu is audited open.
    @MainActor
    func testTheMenuBarExtrasMenu() throws {
        app.launchArguments += ["-\(MenuBarPreference.key)", "YES"]
        app.launch()
        _ = UITestSupport.library(of: app)
        UITestSupport.openMenuBarExtra(app)

        try UITestSupport.audit(app, surface: "the menu bar extra's menu")
        app.typeKey(.escape, modifierFlags: [])
    }
}

// A library machine's window in each state it shows: running with its display, Take Snapshot and Network Activity,
// then the paused, suspended and stopped pages, and the failed page of a guest kernel that panics and stays down
// (ADR-0073).
final class MachineWindowAccessibilityAuditTests: MachineWindowUITestCase {
    override func setUp() async throws {
        try await super.setUp()
        let name = UITestSupport.uniqueName()
        machineName = name
        try UITestSupport.createMachine(name, display: true)
        try UITestSupport.osmates("vm", "start", name, "--wait", "agent")
        let listed = try XCTUnwrap(UITestSupport.status(of: name))
        spec = VirtualMachineSpec(
            id: listed.id, name: name, cpuCount: 1, memorySize: 1,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/dev/null"))))
        worker = XCUIApplication(url: Self.workerApp)
        try UITestSupport.require(window.waitForExistence(timeout: 30), "\(name)'s window")
        worker.activate()
    }

    override func tearDown() async throws {
        let name = machineName
        try await super.tearDown()
        if !name.isEmpty {
            UITestSupport.remove(name)
        }
    }

    func testEachStateAndItsWindows() throws {
        try UITestSupport.audit(worker, window: window, surface: "a running machine's window")

        chooseMachineMenu("Take Snapshot…")
        XCTAssertTrue(window.sheets.firstMatch.waitForExistence(timeout: 5))
        try UITestSupport.audit(worker, window: window, surface: "the window's Take Snapshot")
        worker.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(window.sheets.firstMatch.waitForNonExistence(timeout: 5))

        ioSubmenu("Network Access").menuItems["Show Network Activity"].click()
        let activity = worker.windows["\(machineName) Network Activity"]
        XCTAssertTrue(activity.waitForExistence(timeout: 10))
        try UITestSupport.audit(worker, window: activity, surface: "Network Activity")
        activity.typeKey("w", modifierFlags: .command)

        try UITestSupport.osmates("vm", "pause", machineName)
        XCTAssertTrue(page.waitForExistence(timeout: 10), "the paused page")
        try UITestSupport.audit(worker, window: window, surface: "the paused page")
        try UITestSupport.osmates("vm", "resume", machineName)
        XCTAssertTrue(page.waitForNonExistence(timeout: 10))

        try UITestSupport.osmates("vm", "suspend", machineName)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 120) { self.status?.state == .suspended })
        XCTAssertTrue(page.waitForExistence(timeout: 10), "the suspended page")
        try UITestSupport.audit(worker, window: window, surface: "the suspended page")

        try UITestSupport.osmates("vm", "stop", machineName, "--discard")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { self.status?.state == .stopped })
        XCTAssertTrue(pageButton("start").waitForExistence(timeout: 10), "the stopped page")
        try UITestSupport.audit(worker, window: window, surface: "the stopped page")

        try UITestSupport.osmates("vm", "start", machineName, "--wait", "agent")
        XCTAssertTrue(page.waitForNonExistence(timeout: 30))
        try UITestSupport.osmates(
            "vm", "exec", "--detach", machineName, "--", "sh", "-c",
            "echo 0 > /proc/sys/kernel/panic; echo c > /proc/sysrq-trigger")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { self.status?.state == .failed }, "the kernel's panic")
        XCTAssertTrue(page.waitForExistence(timeout: 10), "the failed page")
        try UITestSupport.audit(worker, window: window, surface: "the failed page")
    }
}
