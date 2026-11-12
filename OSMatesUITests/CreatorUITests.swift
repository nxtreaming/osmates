import OSMatesDomain
import OSMatesTesting
import XCTest

// The creator sheet against the build's daemon (ADR-0047).
final class CreatorUITests: UITestCase {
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
    private var sheet: XCUIElement { app.sheets.firstMatch }

    // A cloud image this test downloads again, so that the creation is in its download.
    @MainActor
    private func startDownloading() -> String {
        UITestSupport.forget("fedora-44")
        let machine = UITestSupport.uniqueName()
        made.append(machine)
        CreatorUITestSupport.open(app)
        CreatorUITestSupport.choose("fedora-44", in: app)
        CreatorUITestSupport.name(machine, in: app)
        CreatorUITestSupport.create(machine, in: app)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { UITestSupport.isDownloading(machine) })
        return machine
    }

    @MainActor
    func testListsEverySystemUnderItsSection() throws {
        CreatorUITestSupport.open(app)

        for choice in [
            "debian-13", "ubuntu-26.04", "fedora-44", "debian-13-desktop", "omarchy", "linux", "macos", "macos-file",
            "windows", "import",
        ] {
            XCTAssertTrue(CreatorUITestSupport.element("creator.choice.\(choice)", in: app).exists, choice)
        }
        for header in ["Linux", "macOS", "Windows", "From Another App"] {
            XCTAssertTrue(sheet.staticTexts[header].exists, header)
        }
        let desktop = CreatorUITestSupport.element("creator.choice.debian-13-desktop", in: app)
        XCTAssertTrue(UITestSupport.text(of: desktop).contains("Downloads about"), UITestSupport.text(of: desktop))
        XCTAssertFalse(app.buttons["creator.continue"].isEnabled, "nothing chosen yet")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
    }

    // Return continues on a chosen system, and Previous goes back to it.
    @MainActor
    func testReturnContinuesAndPreviousGoesBack() throws {
        CreatorUITestSupport.open(app)
        let row = CreatorUITestSupport.element("creator.choice.debian-13", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.click()
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.textFields["creator.name"].waitForExistence(timeout: 5))
        XCTAssertTrue(sheet.staticTexts["Debian 13 (trixie)"].exists, "the form's header")

        app.buttons["creator.previous"].click()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor
    func testShowsProblemsAsLabelsUnderTheirFields() throws {
        CreatorUITestSupport.open(app)
        CreatorUITestSupport.choose("macos", in: app)

        CreatorUITestSupport.name("Not A Name", in: app)
        XCTAssertTrue(
            CreatorUITestSupport.problem(
                "Use lowercase letters, digits and hyphens, not at the start or the end.", in: app
            )
            .waitForExistence(timeout: 2))
        CreatorUITestSupport.name(UITestSupport.uniqueName(), in: app)
        for (field, text) in [("creator.password", "secret"), ("creator.confirmation", "secrets")] {
            UITestSupport.reveal(app.secureTextFields[field], in: sheet)
            app.secureTextFields[field].click()
            app.secureTextFields[field].typeText(text)
        }

        XCTAssertTrue(CreatorUITestSupport.problem("The passwords differ.", in: app).waitForExistence(timeout: 2))
        XCTAssertFalse(app.buttons["creator.create"].isEnabled)
        try UITestSupport.audit(app)
        app.typeKey(.escape, modifierFlags: [])
    }

    // ADR-0125: a macOS machine's form starts at this Mac's language, region, time zone and keyboard, each a pop-up
    // whose first item is This Mac's; the time zones are sections by area.
    @MainActor
    func testMacOSStartsAtThisMacsLanguageAndRegion() throws {
        CreatorUITestSupport.open(app)
        CreatorUITestSupport.choose("macos", in: app)

        for identifier in ["creator.macLanguage", "creator.macRegion", "creator.macTimeZone", "creator.macKeyboard"] {
            XCTAssertTrue(sheet.popUpButtons[identifier].waitForExistence(timeout: 5), identifier)
        }
        let zone = sheet.popUpButtons["creator.macTimeZone"]
        XCTAssertTrue((zone.value as? String)?.hasPrefix("This Mac's Time Zone") == true, "\(zone.value ?? "")")
        UITestSupport.reveal(zone, in: sheet)
        zone.click()
        // The first area's first zone, which the menu shows without scrolling.
        zone.menuItems["Abidjan"].click()
        XCTAssertEqual(zone.value as? String, "Abidjan")
        let keyboard = sheet.popUpButtons["creator.macKeyboard"]
        XCTAssertTrue((keyboard.value as? String)?.hasPrefix("This Mac's Layouts") == true, "\(keyboard.value ?? "")")
        UITestSupport.reveal(keyboard, in: sheet)
        keyboard.click()
        keyboard.menuItems["Dvorak"].click()
        XCTAssertEqual(keyboard.value as? String, "Dvorak")
        XCTAssertTrue(
            sheet.staticTexts["Starts at this Mac's settings. An IPSW older than macOS 27 asks in Setup Assistant."]
                .exists)
        app.typeKey(.escape, modifierFlags: [])
    }

    // One key is one row, however often its file is added.
    @MainActor
    func testAKeyAddedTwiceIsOneRow() throws {
        let key = FileManager.default.temporaryDirectory.appending(path: "\(UITestSupport.uniqueName()).pub")
        try Data((FakeSSHKeys.line(7, comment: "ui@osmates") + "\n").utf8).write(to: key)
        defer { try? FileManager.default.removeItem(at: key) }
        CreatorUITestSupport.open(app)
        CreatorUITestSupport.choose("debian-13", in: app)
        let rows = sheet.checkBoxes.matching(identifier: "creator.key")
        let before = rows.count

        for _ in 0..<2 {
            let add = app.buttons["creator.addKey"]
            UITestSupport.reveal(add, in: sheet)
            add.click()
            try UITestSupport.choose(key, in: app)
        }

        let added = sheet.checkBoxes.matching(
            NSPredicate(format: "identifier == %@ AND label == %@", "creator.key", "ui@osmates"))
        XCTAssertTrue(added.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(added.count, 1)
        XCTAssertEqual(rows.count, before + 1)
        XCTAssertEqual(added.firstMatch.value as? Int, 1, "chosen")
        app.typeKey(.escape, modifierFlags: [])
    }

    // ResourceField: a size typed in GB commits on Return, and VoiceOver reads the field and steppers with their units.
    @MainActor
    func testResourcesReadWithTheirUnits() throws {
        CreatorUITestSupport.open(app)
        CreatorUITestSupport.choose("debian-13", in: app)
        let memory = CreatorUITestSupport.element("creator.memory", in: app)
        UITestSupport.reveal(memory, in: sheet)

        let field = memory.textFields.firstMatch
        CreatorUITestSupport.type("6", into: field, in: app)
        app.typeKey(.return, modifierFlags: [])
        XCTAssertEqual(UITestSupport.text(of: field), "6 GB")
        XCTAssertEqual(memory.steppers.firstMatch.value as? String, "6 GB")
        let cpus = CreatorUITestSupport.element("creator.cpus", in: app)
        XCTAssertTrue((cpus.steppers.firstMatch.value as? String)?.hasSuffix("CPUs") == true)
        try UITestSupport.audit(app)
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor
    func testCreatesADebianMachineAndShowsItsProgress() throws {
        let machine = UITestSupport.uniqueName()
        made.append(machine)
        CreatorUITestSupport.open(app)
        CreatorUITestSupport.choose("debian-13", in: app)
        CreatorUITestSupport.name(machine, in: app)

        CreatorUITestSupport.create(machine, in: app)

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 600) { UITestSupport.status(of: machine)?.state == .stopped })
    }

    // Each Linux server from a cloud image on OSMates' own engine: the Engine picker, its footnote, no Secure Boot
    // there, and a machine that `vm info` puts on the engine (ADR-0187).
    @MainActor
    func testCreatesLinuxServersOnTheEngine() throws {
        for image in ["debian-13", "ubuntu-26.04", "fedora-44"] {
            let machine = UITestSupport.uniqueName()
            made.append(machine)
            CreatorUITestSupport.open(app)
            CreatorUITestSupport.choose(image, in: app)
            CreatorUITestSupport.name(machine, in: app)
            let engine = sheet.popUpButtons["creator.engine"]
            XCTAssertTrue(engine.waitForExistence(timeout: 5), image)
            UITestSupport.reveal(engine, in: sheet)
            XCTAssertEqual(engine.value as? String, "Virtualization.framework", image)
            XCTAssertTrue(sheet.popUpButtons["creator.secureBoot"].exists, image)

            engine.click()
            engine.menuItems["OSMates’ own engine"].click()
            XCTAssertEqual(engine.value as? String, "OSMates’ own engine", image)
            let note = CreatorUITestSupport.element("creator.engineNote", in: app)
            XCTAssertTrue(note.waitForExistence(timeout: 5), image)
            XCTAssertTrue(
                UITestSupport.text(of: note).hasPrefix("With the Mac’s battery"), UITestSupport.text(of: note))
            XCTAssertTrue(sheet.popUpButtons["creator.secureBoot"].waitForNonExistence(timeout: 5), image)

            CreatorUITestSupport.create(machine, in: app)
            XCTAssertTrue(
                UITestSupport.waitUntil(timeout: 900) { UITestSupport.status(of: machine)?.state == .stopped }, image)
            XCTAssertEqual(try MachineSettingsUITestSupport.configuration(of: machine)?.engine, .hypervisor, image)
        }
    }

    // A desktop, an installer and a disk image stay on Virtualization.framework, so their forms have no Engine.
    @MainActor
    func testOnlyALinuxServerHasAnEngine() throws {
        for choice in ["debian-13-desktop", "omarchy", "ubuntu-26.04-server-iso", "linux", "macos", "windows"] {
            CreatorUITestSupport.open(app)
            CreatorUITestSupport.choose(choice, in: app)
            XCTAssertFalse(sheet.popUpButtons["creator.engine"].exists, choice)
            app.typeKey(.escape, modifierFlags: [])
            XCTAssertTrue(sheet.waitForNonExistence(timeout: 5), choice)
        }
    }

    // A disk image by URL: the Source picker on the Disk Image row, an https URL and a checksum, which Create waits for
    // (ADR-0090).
    @MainActor
    func testADiskImageByURLNeedsAChecksum() throws {
        CreatorUITestSupport.open(app)
        CreatorUITestSupport.choose("linux", in: app)
        let source = CreatorUITestSupport.element("creator.imageInput", in: app)
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        source.radioButtons["URL"].click()
        let url = sheet.textFields["creator.imageURL"]
        XCTAssertTrue(url.waitForExistence(timeout: 5))
        XCTAssertFalse(sheet.buttons["creator.chooseFile"].exists, "the URL takes the file's place")

        CreatorUITestSupport.type("http://example.com/os.qcow2", into: url, in: app)
        XCTAssertTrue(CreatorUITestSupport.problem("Give an https URL.", in: app).waitForExistence(timeout: 5))
        CreatorUITestSupport.type("https://example.com/os.qcow2", into: url, in: app)
        XCTAssertTrue(
            CreatorUITestSupport.problem(
                "Give a checksum: a digest, or the URL of the vendor's checksum file.", in: app
            ).waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["creator.create"].isEnabled)
        CreatorUITestSupport.type(
            "sha256:" + String(repeating: "a", count: 64), into: sheet.textFields["creator.checksum"], in: app)
        XCTAssertTrue(
            CreatorUITestSupport.problem(
                "Give a checksum: a digest, or the URL of the vendor's checksum file.", in: app
            ).waitForNonExistence(timeout: 5))
        try UITestSupport.audit(app)

        source.radioButtons["File"].click()
        XCTAssertTrue(sheet.buttons["creator.chooseFile"].waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
    }

    // User-data chosen in the Linux form's Advanced section runs at the machine's first start (ADR-0090).
    @MainActor
    func testUserDataReachesTheMachine() throws {
        let machine = UITestSupport.uniqueName()
        made.append(machine)
        let file = FileManager.default.temporaryDirectory.appending(path: "\(machine)-user-data.yaml")
        try Data(
            """
            #cloud-config
            write_files:
              - path: /etc/osmates-ui-test
                content: "\(machine)"
            """.utf8
        ).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        CreatorUITestSupport.open(app)
        CreatorUITestSupport.choose("debian-13", in: app)
        CreatorUITestSupport.name(machine, in: app)
        let choose = sheet.buttons["creator.chooseUserData"]
        UITestSupport.reveal(choose, in: sheet)
        choose.click()
        try UITestSupport.choose(file, in: app)
        let kind = CreatorUITestSupport.element("creator.userDataKind", in: app)
        XCTAssertTrue(kind.waitForExistence(timeout: 5))
        XCTAssertTrue(
            kind.descendants(matching: .any).matching(UITestSupport.texts("==", "#cloud-config")).firstMatch.exists)
        try UITestSupport.audit(app)

        CreatorUITestSupport.create(machine, in: app)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 600) { UITestSupport.status(of: machine)?.state == .stopped })
        try UITestSupport.osmates("vm", "start", machine, "--wait", "agent")
        XCTAssertEqual(
            try UITestSupport.osmates("vm", "exec", machine, "--", "cat", "/etc/osmates-ui-test")
                .trimmingCharacters(in: .whitespacesAndNewlines),
            machine)
    }

    // Stopping a download asks nothing; what it fetched stays in the cache.
    @MainActor
    func testCancelsACreationDuringTheDownload() throws {
        let machine = startDownloading()
        app.row(machine).click()

        let stop = app.buttons["creation.stop"]
        UITestSupport.reveal(stop, in: app.windows["library"])
        stop.click()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { !self.app.row(machine).exists })
        XCTAssertTrue((try UITestSupport.listing()).creations.allSatisfy { $0.name != machine })
    }

    @MainActor
    func testQuittingTheAppKeepsTheCreationGoing() throws {
        let machine = startDownloading()

        app.terminate()
        let listing = try UITestSupport.listing()
        XCTAssertTrue(
            listing.creations.contains { $0.name == machine } || listing.machines.contains { $0.status.name == machine }
        )
        app.launch()

        XCTAssertTrue(app.row(machine).waitForExistence(timeout: 10))
    }

    // While Create waits for osmatesd, held here by stopping it, Escape, Cancel, Previous and the fields take
    // nothing, so a job that may still start is the form shown; once osmatesd is gone the form takes them again.
    @MainActor
    func testAWaitingCreateKeepsTheFormUntilItFails() throws {
        let machine = UITestSupport.uniqueName()
        made.append(machine)
        CreatorUITestSupport.open(app)
        CreatorUITestSupport.choose("debian-13", in: app)
        CreatorUITestSupport.name(machine, in: app)
        let create = app.buttons["creator.create"]
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { create.isEnabled })
        let controls = [app.buttons["creator.cancel"], app.buttons["creator.previous"], app.textFields["creator.name"]]
        let daemon = try CreatorUITestSupport.daemonProcess()
        XCTAssertEqual(kill(daemon, SIGSTOP), 0)
        // launchd starts another osmatesd at the next request.
        var stopped = true
        defer {
            if stopped { kill(daemon, SIGKILL) }
        }

        create.click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !controls[0].isEnabled })
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(sheet.exists, "Escape leaves a waiting form")
        for control in controls {
            XCTAssertFalse(control.isEnabled, control.identifier)
        }

        XCTAssertEqual(kill(daemon, SIGKILL), 0)
        stopped = false
        XCTAssertTrue(app.staticTexts["The machine could not be created"].waitForExistence(timeout: 30))
        app.buttons["OK"].firstMatch.click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { controls.allSatisfy(\.isEnabled) })
        controls[0].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertNil(UITestSupport.status(of: machine))
    }

    // A machine made elsewhere while the form is open takes its name, and the form says so.
    @MainActor
    func testANameTakenWhileTheFormIsOpenIsRefused() throws {
        let machine = UITestSupport.uniqueName()
        made.append(machine)
        CreatorUITestSupport.open(app)
        CreatorUITestSupport.choose("debian-13", in: app)
        CreatorUITestSupport.name(machine, in: app)
        let taken = CreatorUITestSupport.problem("A machine or a creation has this name.", in: app)
        XCTAssertFalse(taken.exists)

        try UITestSupport.createMachine(machine)

        XCTAssertTrue(taken.waitForExistence(timeout: 30))
        XCTAssertFalse(app.buttons["creator.create"].isEnabled)
        app.typeKey(.escape, modifierFlags: [])
    }

    // ADR-0104, ADR-0115: a disc the read before the copy takes, without Setup's boot image, is refused after its copy;
    // the creation waits for the right one with Microsoft's page, and no worker runs.
    @MainActor
    func testAWrongWindowsISOSaysWhatToDo() throws {
        let machine = UITestSupport.uniqueName()
        made.append(machine)
        let folder = FileManager.default.temporaryDirectory.appending(path: machine, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let iso = try UITestSupport.windowsDisc(
            WindowsMediaSamples.setupWithoutItsBootImage, named: "Win11_noboot.iso", in: folder)
        CreatorUITestSupport.open(app)
        CreatorUITestSupport.choose("windows", in: app)
        CreatorUITestSupport.name(machine, in: app)
        UITestSupport.reveal(app.buttons["creator.chooseFile"], in: sheet)
        app.buttons["creator.chooseFile"].click()
        try UITestSupport.choose(iso, in: app)
        XCTAssertTrue(CreatorUITestSupport.element("creator.fileInfo", in: app).waitForExistence(timeout: 30))
        CreatorUITestSupport.password("Wrong-media-1", in: app)

        CreatorUITestSupport.create(machine, in: app)
        app.row(machine).click()

        let interruption = app.descendants(matching: .any)["creation.interruption"]
        XCTAssertTrue(interruption.waitForExistence(timeout: 120))
        for words in [
            "Win11_noboot.iso is not Microsoft's ISO image of Windows 11 for Arm",
            "efi/microsoft/boot/efisys_noprompt.bin",
        ] {
            XCTAssertTrue(UITestSupport.text(of: interruption).contains(words), UITestSupport.text(of: interruption))
        }
        XCTAssertTrue(app.buttons["creation.downloadPage"].exists)
        XCTAssertEqual(UITestSupport.status(of: machine)?.workerProcessIdentifier, nil)

        let delete = app.buttons["creation.delete"]
        UITestSupport.reveal(delete, in: app.windows["library"])
        delete.click()
        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Delete"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { !self.app.row(machine).exists })
    }

    // ADR-0117: a tiny VMX folder of a synthetic Windows disk comes in from the creator's From Another App…, with the
    // UUID it reads, its preparation and what stays behind.
    @MainActor
    func testImportsAMachineFolder() throws {
        let machine = UITestSupport.uniqueName()
        made.append(machine)
        let folder = FileManager.default.temporaryDirectory.appending(path: machine, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = SyntheticDisk.windowsDisk()
        try ImportFixtures.sparseVMDK(disk, name: "Windows 11.vmdk").write(
            to: folder.appending(path: "Windows 11.vmdk"))
        try ImportFixtures.vmx(uuidBIOS: "42 38 d4 b6 00 90 3e 75-94 06 b3 10 ea fa 2b 1e")
            .write(to: folder.appending(path: "Windows 11.vmx"))

        CreatorUITestSupport.open(app)
        let row = CreatorUITestSupport.element("creator.choice.import", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        UITestSupport.reveal(row, in: sheet)
        row.click()
        app.buttons["creator.continue"].click()
        XCTAssertTrue(app.buttons["creator.import.saveDisc"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["creator.name"].exists, "the name comes with the machine")
        app.buttons["creator.import.choose"].click()
        try UITestSupport.choose(folder, in: app)

        let survey = CreatorUITestSupport.element("creator.import.survey", in: app)
        XCTAssertTrue(survey.waitForExistence(timeout: 30))
        XCTAssertTrue(sheet.staticTexts["B6D43842-9000-753E-9406-B310EAFA2B1E"].exists)
        XCTAssertTrue(CreatorUITestSupport.element("creator.import.staysBehind", in: app).exists)
        try UITestSupport.audit(app)
        CreatorUITestSupport.name(machine, in: app)
        XCTAssertEqual(app.buttons["creator.create"].label, "Import")
        CreatorUITestSupport.create(machine, in: app, timeout: 10)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 120) { UITestSupport.status(of: machine) != nil })
        app.row(machine).click()
        // An import's lines are in the Info inspector, which an earlier run may have left hidden.
        _ = MachineOverviewUITestSupport.inspectorSystem(in: app)
        XCTAssertTrue(app.descendants(matching: .any)["library.imported"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["library.staysBehind"].exists)
    }

    // ADR-0147: a VMX folder of a synthetic Linux disk on NVMe comes in as Linux, with its MAC address and an account.
    @MainActor
    func testImportsALinuxFolder() throws {
        let machine = UITestSupport.uniqueName()
        made.append(machine)
        let folder = FileManager.default.temporaryDirectory.appending(path: machine, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try ImportFixtures.sparseVMDK(SyntheticDisk.linuxDisk(), name: "Debian.vmdk").write(
            to: folder.appending(path: "Debian.vmdk"))
        try ImportFixtures.vmx(
            name: "Debian", disks: [ImportFixtures.VMXDisk("nvme0:0", "Debian.vmdk")], tpm: false,
            generatedMACAddress: "00:0c:29:3e:4f:51"
        ).write(to: folder.appending(path: "Debian.vmx"))

        CreatorUITestSupport.open(app)
        let row = CreatorUITestSupport.element("creator.choice.import", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        UITestSupport.reveal(row, in: sheet)
        row.click()
        app.buttons["creator.continue"].click()
        XCTAssertTrue(app.buttons["creator.import.choose"].waitForExistence(timeout: 5))
        app.buttons["creator.import.choose"].click()
        try UITestSupport.choose(folder, in: app)

        let survey = CreatorUITestSupport.element("creator.import.survey", in: app)
        XCTAssertTrue(survey.waitForExistence(timeout: 30))
        XCTAssertTrue(UITestSupport.text(of: survey).hasPrefix("Linux for Arm"))
        XCTAssertTrue(app.textFields["creator.user"].exists)
        XCTAssertFalse(app.textFields["creator.import.pastedUUID"].exists)
        XCTAssertFalse(app.secureTextFields["creator.password"].exists, "a Linux machine keeps its own sign-in")
        try UITestSupport.audit(app)
        CreatorUITestSupport.type("dat", into: app.textFields["creator.user"], in: app)
        CreatorUITestSupport.name(machine, in: app)
        CreatorUITestSupport.create(machine, in: app, timeout: 10)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 120) { UITestSupport.status(of: machine) != nil })
        app.row(machine).click()
        _ = MachineOverviewUITestSupport.inspectorSystem(in: app)
        let imported = app.descendants(matching: .any)["library.imported"]
        XCTAssertTrue(imported.waitForExistence(timeout: 10))
        XCTAssertTrue(UITestSupport.text(of: imported).hasSuffix("it keeps its MAC address."))
    }

    @MainActor
    func testTheSystemChoicesPassTheAccessibilityAudit() throws {
        CreatorUITestSupport.open(app)
        try UITestSupport.audit(app)
        UITestSupport.reveal(CreatorUITestSupport.element("creator.choice.import", in: app), in: sheet)
        try UITestSupport.audit(app)
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor
    func testTheWindowsFormPassesTheAccessibilityAudit() throws {
        CreatorUITestSupport.open(app)
        CreatorUITestSupport.choose("windows", in: app)
        try UITestSupport.audit(app)
        let storage = sheet.staticTexts["Storage"]
        UITestSupport.reveal(storage, in: sheet)
        try UITestSupport.audit(app)
        app.typeKey(.escape, modifierFlags: [])
    }
}
