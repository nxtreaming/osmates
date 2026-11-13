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
    private func configuration(of name: String) throws -> MachineDetails? {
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

    // A named shared network says its machines get new addresses when OSMates' background service restarts.
    @MainActor
    func testSharedNetworkShowsTheRestartNote() throws {
        let (name, window) = try settingsWindow()
        window.pane("Network").click()
        let shared = window.radioButtons["Shared Network"]
        XCTAssertTrue(shared.waitForExistence(timeout: 5))
        MachineSettingsUITestSupport.click(shared, in: window)

        XCTAssertTrue(
            window.staticTexts.containing(UITestSupport.texts("CONTAINS", "new addresses")).firstMatch
                .waitForExistence(timeout: 10))
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                if case .vmnet(let network, _, _)? = (try? self.configuration(of: name))??.network {
                    return network.mode == .shared
                }
                return false
            })
    }

    // ADR-0148: a host-only network says what it does not reach, and the restart note shows for it too.
    @MainActor
    func testHostOnlySaysItHasNoInternet() throws {
        let (_, window) = try settingsWindow()
        window.pane("Network").click()
        let hostOnly = window.radioButtons["Host-Only Network"]
        XCTAssertTrue(hostOnly.waitForExistence(timeout: 5))
        MachineSettingsUITestSupport.click(hostOnly, in: window)

        XCTAssertTrue(
            window.staticTexts.containing(UITestSupport.texts("CONTAINS", "not the internet")).firstMatch
                .waitForExistence(timeout: 10))
        XCTAssertTrue(window.staticTexts.containing(UITestSupport.texts("CONTAINS", "new addresses")).firstMatch.exists)
        let network = window.popUpButtons["settings.network.name"]
        XCTAssertTrue(network.waitForExistence(timeout: 5), "the network's picker")
    }

    // A blank name leaves Create off and the sheet open; spaces around a name are no part of it.
    @MainActor
    func testNewNetworkRefusesABlankName() throws {
        let (name, window) = try settingsWindow()
        window.pane("Network").click()
        MachineSettingsUITestSupport.click(window.radioButtons["Shared Network"], in: window)
        let new = window.buttons["settings.network.new"]
        XCTAssertTrue(new.waitForExistence(timeout: 10))
        MachineSettingsUITestSupport.click(new, in: window)

        let sheet = app.sheets.firstMatch
        let field = sheet.textFields["settings.network.newName"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("   ")
        XCTAssertFalse(sheet.buttons["Create"].isEnabled, "spaces name no network")
        field.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(sheet.exists, "Return leaves the sheet open")
        field.typeText("lab  ")
        sheet.buttons["Create"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                NetworkChoice((try? self.configuration(of: name))??.network) == .shared(name: "lab")
            })
        XCTAssertFalse(sheet.exists)
    }

    @MainActor
    func testClosingAndReopeningRestoresTheLastPane() throws {
        let (name, window) = try settingsWindow()
        window.pane("Network").click()
        window.typeKey("w", modifierFlags: .command)

        let (_, reopened) = try settingsWindow(of: name)
        XCTAssertTrue(reopened.radioButtons["Shared with the Mac"].waitForExistence(timeout: 5))
    }

    // Linux sound on Virtualization.framework is not supported yet (ADR-0144).
    @MainActor
    func testLinuxMachineHasNoSoundPane() throws {
        let (_, window) = try settingsWindow()
        XCTAssertTrue(window.pane("Display").waitForExistence(timeout: 5))
        XCTAssertFalse(window.pane("Sound").exists)
    }

    @MainActor
    func testHardwareNamesALinuxMachinesEngine() throws {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.osmates("vm", "create", name, "--memory", "1G", "--disk", "8G", "--engine", "hypervisor")
        let (_, window) = try settingsWindow(of: name)
        window.pane("Hardware").click()

        let engine = element("settings.engine", in: window)
        XCTAssertTrue(engine.waitForExistence(timeout: 5))
        XCTAssertEqual(UITestSupport.text(of: engine), "OSMates’ own engine")
        let note = element("settings.engineNote", in: window)
        UITestSupport.reveal(note, in: window)
        XCTAssertTrue(UITestSupport.text(of: note).hasPrefix("With the Mac’s battery"), UITestSupport.text(of: note))
        XCTAssertFalse(element("settings.rosetta", in: window).exists)
        XCTAssertFalse(element("settings.secureBoot", in: window).exists)
        XCTAssertTrue(window.pane("Sound").exists)
        try UITestSupport.audit(app, window: window)
    }

    // The engine's processor name commits on Return while the machine is shut down, as `osmates vm set
    // --processor-name` does (ADR-0096); its Mute and Microphone apply at once (ADR-0099).
    @MainActor
    func testWindowsNamesItsProcessorAndSoundAppliesAtOnce() throws {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try MachineSettingsUITestSupport.clone(
            "OSMATES_UITEST_WINDOWS_MACHINE", "a stopped Windows machine to clone", as: name)
        XCTAssertNotNil(try configuration(of: name)?.processor, "an engine machine has a processor to name")
        let (_, window) = try settingsWindow(of: name)

        let processorName = window.textFields["settings.processorName"]
        XCTAssertTrue(processorName.waitForExistence(timeout: 5))
        XCTAssertEqual(UITestSupport.text(of: processorName), ProcessorModel.standard.name)
        MachineSettingsUITestSupport.type("Lab CPU", into: processorName, in: window)
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? self.configuration(of: name))??.processor?.name == "Lab CPU" })
        MachineSettingsUITestSupport.type("Lab CPU ✓", into: processorName, in: window)
        XCTAssertTrue(
            window.descendants(matching: .any).matching(UITestSupport.texts("CONTAINS", "cannot name a processor"))
                .firstMatch.waitForExistence(timeout: 5),
            "a name the firmware tables cannot carry says why")
        XCTAssertEqual(try configuration(of: name)?.processor?.name, "Lab CPU")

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

    // Remove waits for a selected folder and its selection goes with the folder; Read Only names its folder
    // and changes only that flag.
    @MainActor
    func testSharingPaneNamesItsFolderList() throws {
        let (name, window) = try settingsWindow()
        let folder = FileManager.default.temporaryDirectory.appending(path: "share-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try UITestSupport.osmates("vm", "set", name, "--share", "src=\(folder.path(percentEncoded: false))")
        window.pane("Sharing").click()
        XCTAssertTrue(window.buttons["Add Shared Folder"].waitForExistence(timeout: 5))
        XCTAssertTrue(window.outlines.matching(NSPredicate(format: "label == %@", "Shared Folders")).firstMatch.exists)
        XCTAssertFalse(window.buttons["Remove Shared Folder"].isEnabled, "nothing is selected")

        let readOnly = window.checkBoxes["Read Only for “src”"]
        XCTAssertTrue(readOnly.waitForExistence(timeout: 10))
        MachineSettingsUITestSupport.click(readOnly, in: window)
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? self.configuration(of: name))??.shares.first?.readOnly == true
            })
        XCTAssertEqual(
            try configuration(of: name)?.shares.first?.folder.standardizedFileURL, folder.standardizedFileURL)

        let row = window.outlines.matching(NSPredicate(format: "label == %@", "Shared Folders")).firstMatch
            .outlineRows.containing(UITestSupport.texts("==", "src")).firstMatch
        MachineSettingsUITestSupport.click(row, in: window)
        XCTAssertTrue(window.buttons["Remove Shared Folder"].isEnabled)
        MachineSettingsUITestSupport.click(window.buttons["Remove Shared Folder"], in: window)
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? self.configuration(of: name))??.shares.isEmpty == true })
        XCTAssertFalse(window.buttons["Remove Shared Folder"].isEnabled, "the removed folder's selection went with it")
        try UITestSupport.audit(app, window: window)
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

    // A running machine's disk waits for it to shut down (ADR-0088).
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

    // Sizes, this Mac's screen and Custom…, whose sheet takes a size the machine takes and says what it takes; a
    // machine without a display says how to reach it.
    @MainActor
    func testDisplayPaneOffersSizesAndCustom() throws {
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

        size.click()
        app.menuItems["Custom…"].click()
        let sheet = app.descendants(matching: .any)["settings.customDisplay"].firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        let width = sheet.textFields["settings.customDisplay.width"]
        let height = sheet.textFields["settings.customDisplay.height"]
        XCTAssertEqual(UITestSupport.text(of: width), "1440", "the fields start at the machine's size")
        let change = sheet.buttons["settings.customDisplay.change"]
        XCTAssertFalse(change.isEnabled, "the size it has")
        width.click()
        width.typeKey("a", modifierFlags: .command)
        width.typeText("1601")
        XCTAssertTrue(sheet.descendants(matching: .any)["settings.customDisplay.problem"].waitForExistence(timeout: 5))
        XCTAssertFalse(change.isEnabled, "a Linux width goes in steps of 8")
        width.typeKey("a", modifierFlags: .command)
        width.typeText("1600")
        height.click()
        height.typeKey("a", modifierFlags: .command)
        height.typeText("1000")
        XCTAssertTrue(change.isEnabled)
        try UITestSupport.audit(app)
        change.click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                let display = (try? self.configuration(of: name))??.display
                return display?.width == 1600 && display?.height == 1000
            })
        XCTAssertEqual(size.value as? String, "1600 × 1000", "the picker lists the machine's own size")
        size.click()
        app.menuItems["Custom…"].click()
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        sheet.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5), "Escape cancels")
        try UITestSupport.audit(app, window: window)
        window.typeKey("w", modifierFlags: .command)

        let (_, headless) = try settingsWindow()
        headless.pane("Display").click()
        XCTAssertTrue(
            headless.staticTexts["This machine has no display. Reach it with SSH."].waitForExistence(timeout: 5))
    }

    // The Agents pane is reachable by keyboard: the recording setting, off at first, Show Recordings, which opens the
    // library's Recordings for the machine whether or not it has one, and Allow an Agent… (ADR-0101,
    // ADR-0107 point 6).
    @MainActor
    func testAgentsPane() throws {
        let (name, window) = try settingsWindow()
        window.outlines.firstMatch.click()
        for _ in 0..<7 {
            app.typeKey(.downArrow, modifierFlags: [])
        }
        let picker = window.popUpButtons["settings.recording"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        XCTAssertEqual(picker.value as? String, "Off")
        XCTAssertTrue(window.buttons["settings.agents.allow"].exists)
        XCTAssertFalse(
            window.descendants(matching: .any)["settings.agents.row"].exists, "who may use it is Permissions'")

        UITestSupport.reveal(picker, in: window)
        picker.click()
        app.menuItems["Screens and Output"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? self.configuration(of: name))??.recording == .on })
        XCTAssertTrue(try UITestSupport.osmates("vm", "info", name).contains("Recording: screens and output,"))

        UITestSupport.reveal(picker, in: window)
        picker.click()
        app.menuItems["Screens, Output and Video"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? self.configuration(of: name))??.recording == .video })
        XCTAssertTrue(try UITestSupport.osmates("vm", "info", name).contains("Recording: screens, output and video,"))

        UITestSupport.reveal(picker, in: window)
        picker.click()
        app.menuItems["Trajectory"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? self.configuration(of: name))??.recording == .trajectory })
        XCTAssertTrue(
            try UITestSupport.osmates("vm", "info", name).contains("Recording: screens, output, video, every input"))

        let recordings = window.buttons["settings.showRecordings"]
        XCTAssertTrue(recordings.isEnabled, "no recording yet is no reason to turn it off")
        UITestSupport.reveal(recordings, in: window)
        recordings.click()
        _ = UITestSupport.library(of: app)
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { UITestSupport.sidebarRow("recordings", in: self.app).isSelected })

        let allow = window.buttons["settings.agents.allow"]
        UITestSupport.reveal(allow, in: window)
        allow.click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.buttons["grant.save"].waitForExistence(timeout: 5), "the shared editor")
        sheet.buttons["Cancel"].click()
        try UITestSupport.audit(app, window: window)
    }

    // Show Permissions for This Machine opens the library's Permissions for the machine (ADR-0155).
    @MainActor
    func testShowPermissionsForThisMachine() throws {
        let (_, window) = try settingsWindow()
        window.pane("Agents").click()
        let show = window.buttons["settings.agents.showPermissions"]
        XCTAssertTrue(show.waitForExistence(timeout: 5))
        MachineSettingsUITestSupport.click(show, in: window)
        _ = UITestSupport.library(of: app)
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { UITestSupport.sidebarRow("permissions", in: self.app).isSelected })
    }

    // Programs in This Machine grants the machine's programs snapshots always, which `vm info` and `agents list`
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

    // Lowering Keep asks first, and the answer writes only Keep, so a schedule set meanwhile stays.
    @MainActor
    func testLoweringKeepWritesOnlyKeep() throws {
        let (name, window) = try settingsWindow()
        try UITestSupport.osmates("snapshot", "create", name, "base")
        for _ in 0..<3 {
            try UITestSupport.osmates("snapshot", "revert", name, "base")
        }
        window.pane("Snapshots").click()
        let keep = window.steppers["settings.keep"]
        XCTAssertTrue(keep.waitForExistence(timeout: 5))
        UITestSupport.reveal(keep, in: window)
        // 5 to 4 and 4 to 3 keep the 3 saved before the reverts; 2 deletes one.
        for keeps in [4, 3] {
            keep.decrementArrows.firstMatch.click()
            XCTAssertTrue(
                UITestSupport.waitUntil(timeout: 10) {
                    (try? self.configuration(of: name))??.snapshotPolicy.keep == keeps
                })
        }
        keep.decrementArrows.firstMatch.click()
        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.staticTexts["Keep 2 of each kind?"].waitForExistence(timeout: 5))
        try UITestSupport.osmates("snapshot", "auto", name, "--every", "daily")
        alert.buttons["Delete Snapshots"].click()

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? self.configuration(of: name))??.snapshotPolicy.keep == 2 })
        XCTAssertEqual(try configuration(of: name)?.snapshotPolicy.schedule, .daily)
        XCTAssertEqual(window.popUpButtons["settings.schedule"].value as? String, "Every Day")
    }

    // While Running writes only the schedule, so a keep set meanwhile stays.
    @MainActor
    func testWhileRunningWritesOnlyTheSchedule() throws {
        let (name, window) = try settingsWindow()
        window.pane("Snapshots").click()
        let schedule = window.popUpButtons["settings.schedule"]
        XCTAssertTrue(schedule.waitForExistence(timeout: 5))
        XCTAssertEqual(schedule.value as? String, "Never")
        try UITestSupport.osmates("snapshot", "auto", name, "--keep", "8")

        UITestSupport.reveal(schedule, in: window)
        schedule.click()
        schedule.menuItems["Every Hour"].click()

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? self.configuration(of: name))??.snapshotPolicy.schedule == .hourly
            })
        XCTAssertEqual(try configuration(of: name)?.snapshotPolicy.keep, 8)
        XCTAssertEqual(schedule.value as? String, "Every Hour")
    }

    // The Power pane's toggle reaches the machine, says while it holds, and its footer says what still sleeps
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

    // The Power pane's Start at Login reaches the machine and `vm info`, and its footer says what a restart and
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

    // The Hardware pane's Rosetta reaches the machine and `vm info`, and turns off while the machine runs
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
