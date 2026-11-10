import ApplicationServices
import OSMatesDomain
import XCTest

// A machine's Overview and its Info inspector against the build's daemon: status, agent, how to connect, usage,
// storage with compaction, and discs (ADR-0155 point 8).
final class MachineOverviewUITests: UITestCase {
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

    @MainActor
    private func select(_ name: String) {
        let row = app.row(name)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.click()
        XCTAssertTrue(element("overview.status").waitForExistence(timeout: 10), "Overview")
    }

    @MainActor
    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    @MainActor
    private var library: XCUIElement {
        app.windows["library"]
    }

    @MainActor
    func testStartsAMachineAndShowsItsScreen() throws {
        let name = try machine(display: true)
        select(name)

        app.buttons["toolbar.start"].click()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { UITestSupport.status(of: name)?.state == .running })
        XCTAssertTrue(app.images["Screen of \(name)"].firstMatch.waitForExistence(timeout: 30))
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                UITestSupport.text(of: self.element("overview.status")) == "Running"
            })
        // VZ's guest runs outside the worker (ADR-0076); only the worker's memory shows (ADR-0149).
        XCTAssertFalse(app.staticTexts["Guest CPU"].waitForExistence(timeout: 6))
        XCTAssertTrue(
            app.staticTexts.matching(UITestSupport.named("OSMates’ Process")).firstMatch.waitForExistence(timeout: 15))
    }

    // The facts that rarely change are the inspector's, which ⌃⌘I and the toolbar's button hide and show; its Machine
    // Settings… opens the machine's settings.
    @MainActor
    func testTheInspectorHasTheMachinesFacts() throws {
        let name = try machine()
        select(name)
        let system = MachineOverviewUITestSupport.inspectorSystem(in: app)
        let inspectorButton = app.buttons["toolbar.inspector"]
        XCTAssertTrue(UITestSupport.text(of: system).hasPrefix("Debian"), UITestSupport.text(of: system))
        XCTAssertFalse(app.links["library.startAtLogin"].exists, "Start at Login is in Machine Settings > Power")

        app.typeKey("i", modifierFlags: [.command, .control])
        XCTAssertTrue(system.waitForNonExistence(timeout: 5))
        inspectorButton.click()
        XCTAssertTrue(system.waitForExistence(timeout: 5))

        let settings = element("overview.openSettings")
        UITestSupport.reveal(settings, in: library)
        settings.click()
        XCTAssertTrue(UITestSupport.machineSettingsWindow(in: app).waitForExistence(timeout: 10))
    }

    // The Overview names the agent that uses the machine; its Take Control pauses the agent and brings the machine's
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

        let take = app.buttons["overview.takeControl"]
        XCTAssertTrue(take.waitForExistence(timeout: 10))
        UITestSupport.reveal(take, in: library)
        XCTAssertTrue(element("overview.agent").exists)
        XCTAssertTrue(app.buttons["overview.endAgentSession"].exists)
        XCTAssertTrue(app.buttons["overview.showActivity"].exists)
        take.click()

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? agent.answer("input_actions", click))?.text.contains("The person took control") == true
            })
        let worker = UITestSupport.status(of: name)?.workerProcessIdentifier
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { UITestSupport.frontmostProcess() == worker })
        app.activate()
        let resume = app.buttons["overview.resumeAgent"]
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        UITestSupport.reveal(resume, in: library)
        resume.click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? agent.answer("input_actions", click))?.isError == false })
    }

    // An engine machine that runs shows how busy it is and, when the Mac tells, the power it draws (ADR-0076).
    @MainActor
    func testShowsTheUsageOfARunningEngineMachine() async throws {
        // Async code on the main actor, where a failure must not stop the test (UITestCase).
        continueAfterFailure = true
        let work = FileManager.default.temporaryDirectory.appending(
            path: "osmates-ui-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let spec = try await UITestSupport.startFirmwareMachine(UITestSupport.uniqueName("uiactivity"), in: work)
        defer {
            _ = try? UITestSupport.osmates("vm", "stop", "--force", spec.id.description)
            _ = UITestSupport.waitUntil(timeout: 60) { UITestSupport.status(of: spec.name)?.state.isFinal ?? true }
        }
        try UITestSupport.require(
            UITestSupport.waitUntil(timeout: 60) { UITestSupport.status(of: spec.name)?.state == .running },
            "\(spec.name) runs")

        app.row(spec.name).click()

        try UITestSupport.require(app.staticTexts["Guest CPU"].waitForExistence(timeout: 15), "the usage")
        XCTAssertTrue(app.staticTexts["Mac CPU"].exists)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let info = try decoder.decode(
            MachineInfo.self, from: Data(UITestSupport.osmates("vm", "info", spec.name, "--json").utf8))
        if info.activity?.watts != nil {
            XCTAssertTrue(app.staticTexts["Power"].waitForExistence(timeout: 15), "osmatesd gives the power")
            let power = UITestSupport.text(of: app.staticTexts["overview.power"])
            XCTAssertTrue(power.hasSuffix(" W"), power)
        } else {
            XCTAssertFalse(app.staticTexts["Power"].exists, "the Mac did not tell")
        }
        // The worker holds the guest's memory, which its figure counts (ADR-0149).
        XCTAssertTrue(
            app.staticTexts.matching(UITestSupport.named("Memory in Use")).firstMatch.waitForExistence(timeout: 15))
        // A spec file's machine has no SSH or discs of the library's, and the inspector says where it comes from.
        XCTAssertFalse(element("overview.ssh.command").exists)
        XCTAssertFalse(element("overview.discs").exists)
    }

    // A machine without a display shows the address ssh dials and the command, and offers a terminal in place of its
    // window (ADR-0056).
    @MainActor
    func testHeadlessMachineOffersSSH() throws {
        let name = try machine()
        try UITestSupport.osmates("vm", "start", name)
        select(name)

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { UITestSupport.status(of: name)?.state == .running })
        XCTAssertTrue(app.buttons["toolbar.shutDown"].waitForExistence(timeout: 10))
        let openTerminal = app.buttons["toolbar.openTerminal"]
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { openTerminal.exists && openTerminal.isEnabled })
        XCTAssertFalse(app.buttons["toolbar.showWindow"].exists)
        XCTAssertTrue(app.buttons["overview.openTerminal"].exists)
        let address = element("overview.address")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { IPv4Address(UITestSupport.text(of: address)) != nil })
        let command = UITestSupport.text(of: element("overview.ssh.command"))
        XCTAssertTrue(command == "ssh \(name)" || command.hasSuffix("osmates' ssh \(name)"), command)
        XCTAssertTrue(app.buttons["overview.ssh.command.copy"].exists)
    }

    // With ssh by name off, the Overview's Turn On… opens Settings at the switch, which writes the Include (ADR-0056).
    @MainActor
    func testTurnOnOpensSSHByNameInSettings() throws {
        let name = try machine()
        select(name)
        let turnOn = app.buttons["overview.ssh.turnOn"]
        try XCTSkipUnless(turnOn.waitForExistence(timeout: 5), "ssh by name is on in this account")
        UITestSupport.reveal(turnOn, in: library)

        turnOn.click()

        let toggle = element("settings.ssh")
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        XCTAssertEqual(toggle.value as? Int, 0)
    }

    @MainActor
    func testShutDownLeavesAStoppedScreen() throws {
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

    // ADR-0152: Discs records a disc for a shut-down machine's next start, and Eject takes it out.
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
            (try? MachineOverviewUITestSupport.info(of: name))?.discDrives?.first?.disc
        }

        let insert = app.buttons["overview.insertDisc"]
        XCTAssertTrue(insert.waitForExistence(timeout: 5))
        UITestSupport.reveal(insert, in: library)
        insert.click()
        try UITestSupport.choose(image, in: app)

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { disc()?.lastPathComponent == image.lastPathComponent },
            "vm info's disc is \(disc()?.path ?? "none")")
        let discName = element("overview.disc.name")
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 5) { UITestSupport.text(of: discName).contains(image.lastPathComponent) },
            "the row reads \(UITestSupport.text(of: discName))")
        app.buttons["overview.ejectDisc"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { disc() == nil })
    }

    // A shut-down machine whose disk is in many pieces is offered Compact Disk…, which asks first (ADR-0053).
    @MainActor
    func testOffersCompactionForAFragmentedMachine() throws {
        let name = try machine()
        try MachineOverviewUITestSupport.fragmentDisk(of: name)
        select(name)

        let compact = app.buttons["overview.compactDisk"]
        XCTAssertTrue(compact.waitForExistence(timeout: 30), "osmatesd counts the disk once it is asked")
        XCTAssertTrue(element("overview.fragmented").exists)
        UITestSupport.reveal(compact, in: library)
        compact.click()

        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10))
        XCTAssertTrue(alert.staticTexts["Compact the disk of “\(name)”?"].exists)
        alert.buttons["Cancel"].click()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        XCTAssertTrue(try MachineOverviewUITestSupport.jobs(of: name).filter { $0.kind == .compactDisk }.isEmpty)
    }

    // While the disk is compacted the Overview shows how far it is with Cancel, and Start is off; Cancel ends that job
    // and the disk stays in pieces (ADR-0053). The copy of fragmentDisk's 4 GiB outlasts the clicks: a job that ended
    // on its own fails the test.
    @MainActor
    func testCancelsACompaction() throws {
        let name = try machine()
        try MachineOverviewUITestSupport.fragmentDisk(of: name)
        select(name)
        compact()

        let progress = element("overview.compaction")
        XCTAssertTrue(progress.waitForExistence(timeout: 10), "the progress shows while the job runs")
        let cancel = app.buttons["overview.compaction.cancel"]
        try UITestSupport.require(cancel.exists && cancel.isEnabled, "Cancel beside the progress")
        XCTAssertFalse(app.buttons["toolbar.start"].isEnabled, "a machine being compacted does not start")
        cancel.click()

        let job = try XCTUnwrap(try compaction(of: name), "the job Compact started")
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 30) { (try? self.compaction(of: name))?.state.isFinal == true })
        XCTAssertEqual(try compaction(of: name)?.id, job.id)
        XCTAssertEqual(try compaction(of: name)?.state, .cancelled, "the copy ended before Cancel was clicked")
        XCTAssertTrue(progress.waitForNonExistence(timeout: 10))
        XCTAssertTrue(element("overview.fragmented").waitForExistence(timeout: 30), "the disk stays as it was")
    }

    // Left alone, the compaction ends: the disk is in few pieces, Compact Disk… is no longer offered, and the machine
    // starts again (ADR-0053).
    @MainActor
    func testCompactsAFragmentedMachine() throws {
        let name = try machine()
        try MachineOverviewUITestSupport.fragmentDisk(of: name)
        select(name)
        compact()

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 120) { (try? self.compaction(of: name))?.state.isFinal == true },
            "the compaction ends")
        XCTAssertEqual(try compaction(of: name)?.state, .succeeded)
        XCTAssertTrue(element("overview.compaction").waitForNonExistence(timeout: 10))
        XCTAssertTrue(element("overview.fragmented").waitForNonExistence(timeout: 30), "osmatesd counts the new disk")
        XCTAssertFalse(app.buttons["overview.compactDisk"].exists)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.app.buttons["toolbar.start"].isEnabled })
    }

    // Compact Disk… of the selected machine, once osmatesd counted its disk, and the alert's Compact.
    @MainActor
    private func compact() {
        let compact = app.buttons["overview.compactDisk"]
        XCTAssertTrue(compact.waitForExistence(timeout: 30), "osmatesd counts the disk once it is asked")
        UITestSupport.reveal(compact, in: library)
        compact.click()
        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10))
        alert.buttons["Compact"].click()
    }

    private func compaction(of name: String) throws -> JobStatus? {
        try MachineOverviewUITestSupport.jobs(of: name).first { $0.kind == .compactDisk }
    }

    // This check needs two macOS guests running at once to fill the available slots (ADR-0104).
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
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                UITestSupport.text(of: self.element("overview.status")) == "Waiting to Start"
            })
        XCTAssertTrue(app.buttons["overview.cancelStart"].exists)
        try UITestSupport.osmates("vm", "stop", names[0])
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 120) { UITestSupport.status(of: names[2])?.state == .running })
    }

    @MainActor
    func testPassesTheAccessibilityAudit() throws {
        let name = try machine()
        select(name)

        try UITestSupport.audit(app)
        UITestSupport.reveal(element("overview.discs"), in: library)
        try UITestSupport.audit(app)
    }
}
