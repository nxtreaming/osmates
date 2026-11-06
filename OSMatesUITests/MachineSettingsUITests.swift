import OSMatesDomain
import XCTest

// A machine's Settings window against the build's daemon (ADR-0079).
final class MachineSettingsUITests: UITestCase {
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
    private func settingsWindow(of name: String? = nil) throws -> (name: String, window: XCUIElement) {
        let name =
            try name
            ?? {
                let name = UITestSupport.uniqueName()
                made.append(name)
                try UITestSupport.createMachine(name)
                return name
            }()
        return (name, MachineSettingsUITestSupport.open(name, in: app))
    }

    @MainActor
    private func configuration(of name: String) throws -> MachineConfiguration? {
        try MachineSettingsUITestSupport.configuration(of: name)
    }

    @MainActor
    private func element(_ identifier: String, in window: XCUIElement) -> XCUIElement {
        MachineSettingsUITestSupport.element(identifier, in: window)
    }

    // Finder's "ubuntu Info": the Window menu never lists two windows named after one machine.
    @MainActor
    func testTitleNamesTheMachine() throws {
        let (name, _) = try settingsWindow()
        XCTAssertTrue(
            app.windows.matching(UITestSupport.titled("\(name) Settings")).firstMatch.waitForExistence(timeout: 5))
        app.menuBars.menuBarItems["Window"].click()
        XCTAssertTrue(
            app.menuBars.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", "\(name) Settings")).firstMatch
                .waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
    }

    // The pane's Shut Down stops the machine.
    @MainActor
    func testHardwareWaitsForShutDownWhileRunning() throws {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.createMachine(name)
        try UITestSupport.osmates("vm", "start", name)
        let (_, window) = try settingsWindow(of: name)

        let processors = element("settings.processors", in: window).steppers.firstMatch
        XCTAssertTrue(processors.waitForExistence(timeout: 5))
        XCTAssertFalse(processors.isEnabled)
        XCTAssertEqual(
            UITestSupport.text(of: window.staticTexts["settings.hardwareWaits"]),
            "Shut down “\(name)” to change its hardware.")
        try UITestSupport.audit(app, window: window)

        let shutDown = window.buttons["settings.shutDown"]
        UITestSupport.reveal(shutDown, in: window)
        shutDown.click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 120) { UITestSupport.status(of: name)?.state == .stopped })
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { processors.isEnabled })
        XCTAssertFalse(window.staticTexts["settings.hardwareWaits"].exists)
    }

    @MainActor
    func testChangingCPUsWhileStoppedReachesTheMachine() throws {
        let (name, window) = try settingsWindow()
        let processors = element("settings.processors", in: window).steppers.firstMatch
        UITestSupport.reveal(processors, in: window)
        processors.incrementArrows.firstMatch.click()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? self.configuration(of: name))??.cpuCount == 5 })
        try UITestSupport.osmates("vm", "start", name, "--wait", "agent")
        XCTAssertEqual(
            try UITestSupport.osmates("vm", "exec", name, "--", "nproc").trimmingCharacters(
                in: .whitespacesAndNewlines),
            "5")
    }

    // ResourceField: memory typed in GB commits on Return, reads with its unit, and steps to whole GB.
    @MainActor
    func testMemoryTakesATypedSizeAndSteps() throws {
        let (name, window) = try settingsWindow()
        let memory = element("settings.memory", in: window)
        XCTAssertTrue(memory.waitForExistence(timeout: 5))
        let field = memory.textFields.firstMatch

        MachineSettingsUITestSupport.type("2", into: field, in: window)
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? self.configuration(of: name))??.memorySize == 2 << 30 })
        XCTAssertEqual(UITestSupport.text(of: field), "2 GB")

        memory.steppers.firstMatch.incrementArrows.firstMatch.click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? self.configuration(of: name))??.memorySize == 3 << 30 })
        XCTAssertEqual(memory.steppers.firstMatch.value as? String, "3 GB")
    }

    @MainActor
    func testSharedNetworkShowsTheRestartNote() throws {
        let (_, window) = try settingsWindow()
        window.pane("Network").click()
        let shared = window.radioButtons["Shared with other machines"]
        XCTAssertTrue(shared.waitForExistence(timeout: 5))
        UITestSupport.reveal(shared, in: window)
        shared.click()

        XCTAssertTrue(
            window.staticTexts.containing(UITestSupport.texts("CONTAINS", "new addresses")).firstMatch
                .waitForExistence(timeout: 10))
    }

    // ADR-0148: a host-only network says what it does not reach, and the restart note shows for it too.
    @MainActor
    func testHostOnlySaysItHasNoInternet() throws {
        let (_, window) = try settingsWindow()
        window.pane("Network").click()
        let hostOnly = window.radioButtons["Host-only"]
        XCTAssertTrue(hostOnly.waitForExistence(timeout: 5))
        UITestSupport.reveal(hostOnly, in: window)
        hostOnly.click()

        XCTAssertTrue(
            window.staticTexts.containing(UITestSupport.texts("CONTAINS", "not the internet")).firstMatch
                .waitForExistence(timeout: 10))
        XCTAssertTrue(window.staticTexts.containing(UITestSupport.texts("CONTAINS", "new addresses")).firstMatch.exists)
        let network = window.popUpButtons["settings.network.name"]
        XCTAssertTrue(network.waitForExistence(timeout: 5), "the network's picker")
    }

    @MainActor
    func testClosingAndReopeningRestoresTheLastPane() throws {
        let (name, window) = try settingsWindow()
        window.pane("Network").click()
        window.typeKey("w", modifierFlags: .command)

        let (_, reopened) = try settingsWindow(of: name)
        XCTAssertTrue(reopened.radioButtons["Private (NAT)"].waitForExistence(timeout: 5))
    }

    // Linux machines on Virtualization.framework have no sound until LX-08 (ADR-0144).
    @MainActor
    func testLinuxMachineHasNoSoundPane() throws {
        let (_, window) = try settingsWindow()
        XCTAssertTrue(window.pane("Display").waitForExistence(timeout: 5))
        XCTAssertFalse(window.pane("Sound").exists)
    }

    // The engine's processor name is the command line's (A4); its Mute and Microphone apply at once (ADR-0099).
    @MainActor
    func testWindowsSoundAppliesAtOnce() throws {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try MachineSettingsUITestSupport.clone(
            "OSMATES_UITEST_WINDOWS_MACHINE", "a stopped Windows machine to clone", as: name)
        XCTAssertNotNil(try configuration(of: name)?.processor, "an engine machine has a processor to name")
        let (_, window) = try settingsWindow(of: name)

        XCTAssertTrue(element("settings.processors", in: window).waitForExistence(timeout: 5))
        XCTAssertFalse(element("settings.processorName", in: window).exists)
        XCTAssertFalse(
            window.staticTexts.containing(UITestSupport.texts("CONTAINS", "Processor Name")).firstMatch.exists)
        try MachineSettingsUITestSupport.togglesSound(of: name, in: window, applies: "Changes apply at once.")
        try UITestSupport.audit(app, window: window)
    }

    // A macOS machine on Virtualization.framework keeps its run's sound: changes apply from its next start (ADR-0144).
    @MainActor
    func testMacOSSoundAppliesFromTheNextStart() throws {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try MachineSettingsUITestSupport.clone(
            "OSMATES_UITEST_MACOS_MACHINE", "a stopped macOS machine to clone", as: name)
        let (_, window) = try settingsWindow(of: name)

        try MachineSettingsUITestSupport.togglesSound(
            of: name, in: window, applies: "Changes apply from the machine’s next start.")
        try UITestSupport.audit(app, window: window)
    }

    @MainActor
    func testSharingPaneNamesItsFolderList() throws {
        let (_, window) = try settingsWindow()
        window.pane("Sharing").click()
        XCTAssertTrue(window.buttons["Add Shared Folder"].waitForExistence(timeout: 5))
        XCTAssertTrue(window.outlines.matching(NSPredicate(format: "label == %@", "Shared Folders")).firstMatch.exists)
    }

    @MainActor
    func testPanesAreReachableByKeyboard() throws {
        let (_, window) = try settingsWindow()
        window.outlines.firstMatch.click()
        for _ in 0..<6 {
            app.typeKey(.downArrow, modifierFlags: [])
        }
        XCTAssertTrue(window.steppers["settings.keep"].waitForExistence(timeout: 5))
    }

    // ST-01: a running machine's disk waits for it to shut down (ADR-0088).
    @MainActor
    func testStorageWaitsWhileRunning() throws {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.createMachine(name)
        try UITestSupport.osmates("vm", "start", name)
        let (_, window) = try settingsWindow(of: name)
        window.pane("Storage").click()

        XCTAssertTrue(window.buttons["settings.growDisk"].waitForExistence(timeout: 5))
        XCTAssertFalse(window.buttons["settings.growDisk"].isEnabled)
        XCTAssertFalse(element("settings.diskSize", in: window).steppers.firstMatch.isEnabled)
        XCTAssertEqual(
            UITestSupport.text(of: window.staticTexts["settings.diskWaits"]),
            "Shut down “\(name)” to change its disk size.")
        try UITestSupport.audit(app, window: window)
    }

    @MainActor
    func testGrowsAStoppedMachinesDisk() throws {
        let (name, window) = try settingsWindow()
        window.pane("Storage").click()
        let field = element("settings.diskSize", in: window).textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertEqual(UITestSupport.text(of: field), "9 GB")
        let grow = window.buttons["settings.growDisk"]
        UITestSupport.reveal(grow, in: window)
        grow.click()
        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["Grow the disk of “\(name)” to 9 GB?"].exists)
        alert.buttons["Grow"].click()

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 30) { (try? self.configuration(of: name))??.diskSize == 9 << 30 })
        XCTAssertTrue(
            window.staticTexts.containing(UITestSupport.texts("CONTAINS", "at its next start")).firstMatch
                .waitForExistence(timeout: 10))
    }

    // A5: sizes and this Mac's screen, no Custom… sheet; a machine without a display says how to reach it.
    @MainActor
    func testDisplayPaneOffersSizesWithoutCustom() throws {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.createMachine(name, display: true)
        let (_, window) = try settingsWindow(of: name)
        window.pane("Display").click()

        let size = window.popUpButtons["settings.displaySize"]
        XCTAssertTrue(size.waitForExistence(timeout: 5))
        XCTAssertEqual(size.value as? String, "1280 × 800")
        size.click()
        XCTAssertTrue(
            app.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", "This Mac’s Screen")).firstMatch.exists)
        app.menuItems["1440 × 900"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? self.configuration(of: name))??.display?.width == 1440 })
        XCTAssertFalse(window.buttons["Custom…"].exists)
        try UITestSupport.audit(app, window: window)
        window.typeKey("w", modifierFlags: .command)

        let (_, headless) = try settingsWindow()
        headless.pane("Display").click()
        XCTAssertTrue(
            headless.staticTexts["This machine has no display. Reach it with SSH."].waitForExistence(timeout: 5))
    }

    // The Agents pane, which took the Recording pane's place, is reachable by keyboard: who may use the machine, Allow
    // an Agent…, and the recording setting, off at first; Show Recordings waits for a recording (ADR-0101, ADR-0107
    // point 6).
    @MainActor
    func testAgentsPane() throws {
        let (name, window) = try settingsWindow()
        window.outlines.firstMatch.click()
        for _ in 0..<7 {
            app.typeKey(.downArrow, modifierFlags: [])
        }
        XCTAssertTrue(window.buttons["settings.agents.allow"].waitForExistence(timeout: 5))
        XCTAssertTrue(
            window.staticTexts["No agent may use this machine yet. The first time one asks, OSMates asks you."].exists)
        let picker = window.popUpButtons["settings.recording"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        XCTAssertEqual(picker.value as? String, "Off")
        XCTAssertFalse(window.buttons["settings.showRecordings"].isEnabled)

        UITestSupport.reveal(picker, in: window)
        picker.click()
        app.menuItems["Screens and Output"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? self.configuration(of: name))??.recording == .on })
        XCTAssertTrue(try UITestSupport.osmates("vm", "info", name).contains("Recording: screens and output,"))
        XCTAssertFalse(window.buttons["settings.showRecordings"].isEnabled, "no agent's session was recorded yet")

        UITestSupport.reveal(picker, in: window)
        picker.click()
        app.menuItems["Screens, Output and Video"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? self.configuration(of: name))??.recording == .video })
        XCTAssertTrue(try UITestSupport.osmates("vm", "info", name).contains("Recording: screens, output and video,"))

        try UITestSupport.osmates(
            "agents", "allow", UITestSupport.runner, "--vm", name, "--scope", "observe", "--for", "24h")
        defer { _ = try? UITestSupport.osmates("agents", "revoke", UITestSupport.runner) }
        window.outlines.firstMatch.click()
        app.typeKey(.upArrow, modifierFlags: [])
        app.typeKey(.downArrow, modifierFlags: [])
        XCTAssertTrue(window.descendants(matching: .any)["settings.agents.row"].waitForExistence(timeout: 10))
        try UITestSupport.audit(app, window: window)
    }

    // AG-24: Programs in This Machine grants the machine's programs snapshots always, which `vm info` and `agents list`
    // show, and off revokes it (ADR-0131).
    @MainActor
    func testProgramsInThisMachine() throws {
        let (name, window) = try settingsWindow()
        window.pane("Agents").click()
        let toggle = window.descendants(matching: .any)["settings.agents.guest"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertTrue(
            window.staticTexts.containing(UITestSupport.texts("CONTAINS", "run osmates-agent host")).firstMatch
                .exists)
        XCTAssertTrue(
            try UITestSupport.osmates("vm", "info", name).contains(
                "Programs in it may not ask for its snapshots, reverts or restarts."))

        UITestSupport.reveal(toggle, in: window)
        toggle.click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? UITestSupport.osmates("vm", "info", name))?.contains(
                    "Programs in it may ask for its snapshots, reverts and restarts") == true
            })
        XCTAssertTrue(try UITestSupport.osmates("agents", "list").contains("Programs in \(name)"))
        UITestSupport.reveal(toggle, in: window)
        toggle.click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? UITestSupport.osmates("vm", "info", name))?.contains("may not ask") == true
            })
        try UITestSupport.audit(app, window: window)
    }

    // WE-08: the Power pane's toggle reaches the machine, says while it holds, and its footer says what still sleeps
    // the Mac (ADR-0109).
    @MainActor
    func testPowerPaneSaysTheLidStillSleepsTheMac() throws {
        let (name, window) = try settingsWindow()
        window.pane("Power").click()
        let toggle = window.descendants(matching: .any)["settings.keepAwake"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        let footer = window.staticTexts["settings.keepAwakeFooter"]
        XCTAssertTrue(
            UITestSupport.text(of: footer).contains(
                "Closing the lid, choosing Sleep from the Apple menu or a low battery still puts the Mac to sleep"))

        UITestSupport.reveal(toggle, in: window)
        toggle.click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? self.configuration(of: name))??.keepsMacAwake == true })
        XCTAssertTrue(try UITestSupport.osmates("vm", "info", name).contains("Keeps the Mac awake while it runs;"))
        XCTAssertFalse(window.staticTexts["settings.keepingAwake"].exists, "a stopped machine keeps nothing awake")
        try UITestSupport.osmates("vm", "start", name, "--no-window")
        XCTAssertTrue(window.staticTexts["settings.keepingAwake"].waitForExistence(timeout: 30))
    }

    // DV-12: the Power pane's Start at Login reaches the machine and `vm info`, and its footer says what a restart and
    // FileVault do (ADR-0123).
    @MainActor
    func testPowerPaneStartsAtLogin() throws {
        let (name, window) = try settingsWindow()
        window.pane("Power").click()
        let toggle = window.descendants(matching: .any)["settings.startAtLogin"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        let footer = window.staticTexts["settings.startAtLoginFooter"]
        XCTAssertTrue(
            UITestSupport.text(of: footer).contains("With FileVault on, macOS can’t log in by itself"))

        UITestSupport.reveal(toggle, in: window)
        toggle.click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? self.configuration(of: name))??.startsAtLogin == true })
        XCTAssertTrue(
            try UITestSupport.osmates("vm", "info", name).contains(
                "Starts without a window when the person logs in to the Mac"))
        UITestSupport.reveal(toggle, in: window)
        toggle.click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? self.configuration(of: name))??.startsAtLogin == nil })
    }

    // LX-06: the Hardware pane's Rosetta reaches the machine and `vm info`, and turns off while the machine runs
    // (ADR-0134).
    @MainActor
    func testHardwarePaneTurnsOnRosetta() throws {
        let (name, window) = try settingsWindow()
        let toggle = window.descendants(matching: .any)["settings.rosetta"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertTrue(
            UITestSupport.text(of: window.staticTexts["settings.rosettaFooter"]).hasPrefix(
                "Linux programs built for Intel processors run through Rosetta."))

        UITestSupport.reveal(toggle, in: window)
        toggle.click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? self.configuration(of: name))??.rosetta == true })
        XCTAssertTrue(
            try UITestSupport.osmates("vm", "info", name).contains(
                "Rosetta: on, for x86_64 Linux programs from the machine's next start."))
        try UITestSupport.osmates("vm", "start", name, "--no-window")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { !toggle.isEnabled })
    }

    @MainActor
    func testASmallerSizeIsNotOffered() throws {
        let (name, window) = try settingsWindow()
        window.pane("Storage").click()
        let size = element("settings.diskSize", in: window)
        let field = size.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        let stepper = size.steppers.firstMatch
        UITestSupport.reveal(stepper, in: window)
        stepper.decrementArrows.firstMatch.click()
        XCTAssertEqual(UITestSupport.text(of: field), "9 GB")
        MachineSettingsUITestSupport.type("4", into: field, in: window)
        XCTAssertEqual(UITestSupport.text(of: field), "9 GB")
        XCTAssertEqual(try configuration(of: name)?.diskSize, 8 << 30)
    }
}
