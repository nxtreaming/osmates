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
    private func openCreator() {
        XCTAssertTrue(app.buttons["toolbar.newMachine"].waitForExistence(timeout: 10))
        app.typeKey("n", modifierFlags: .command)
        XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 5))
    }

    @MainActor
    private func choose(_ choice: String) {
        let row = app.sheets.firstMatch.descendants(matching: .any)["creator.choice.\(choice)"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.click()
        app.buttons["creator.continue"].click()
        XCTAssertTrue(app.textFields["creator.name"].waitForExistence(timeout: 5))
    }

    @MainActor
    private func name(_ name: String) {
        let field = app.textFields["creator.name"]
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(name)
    }

    // Create waits for the space the machine needs, which osmatesd measures.
    @MainActor
    private func create(_ machine: String) {
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { self.app.buttons["creator.create"].isEnabled })
        app.buttons["creator.create"].click()
        XCTAssertTrue(app.row(machine).waitForExistence(timeout: 10))
    }

    // A cloud image this test downloads again, so that the creation is in its download.
    @MainActor
    private func startDownloading() -> String {
        UITestSupport.forget("fedora-44")
        let machine = UITestSupport.uniqueName()
        made.append(machine)
        openCreator()
        choose("fedora-44")
        name(machine)
        create(machine)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { UITestSupport.isDownloading(machine) })
        return machine
    }

    @MainActor
    func testListsEverySystem() throws {
        openCreator()

        let choices = [
            "debian-13", "debian-13-desktop", "ubuntu-26.04", "fedora-44", "linux", "macos", "macos-file", "windows",
        ]
        for choice in choices {
            XCTAssertTrue(app.sheets.firstMatch.descendants(matching: .any)["creator.choice.\(choice)"].exists, choice)
        }
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor
    func testShowsProblemsForABadNameAndMismatchedPasswords() throws {
        openCreator()
        choose("macos")

        name("Not A Name")
        XCTAssertTrue(
            app.staticTexts["Use lowercase letters, digits and hyphens, not at the start or the end."].waitForExistence(
                timeout: 2))
        name(UITestSupport.uniqueName())
        let sheet = app.sheets.firstMatch
        for (field, text) in [("creator.password", "secret"), ("creator.confirmation", "secrets")] {
            UITestSupport.reveal(app.secureTextFields[field], in: sheet)
            app.secureTextFields[field].click()
            app.secureTextFields[field].typeText(text)
        }

        XCTAssertTrue(app.staticTexts["The passwords differ."].waitForExistence(timeout: 2))
        XCTAssertFalse(app.buttons["creator.create"].isEnabled)
        app.typeKey(.escape, modifierFlags: [])
    }

    // ADR-0125: a macOS machine's form starts at this Mac's language, region, time zone and keyboard, each a pop-up
    // whose first item is This Mac's.
    @MainActor
    func testMacOSStartsAtThisMacsLanguageAndRegion() throws {
        openCreator()
        choose("macos")

        let sheet = app.sheets.firstMatch
        for identifier in ["creator.macLanguage", "creator.macRegion", "creator.macTimeZone", "creator.macKeyboard"] {
            XCTAssertTrue(sheet.descendants(matching: .any)[identifier].waitForExistence(timeout: 5), identifier)
        }
        let keyboard = sheet.popUpButtons["creator.macKeyboard"]
        XCTAssertTrue((keyboard.value as? String)?.hasPrefix("This Mac's Layouts") == true, "\(keyboard.value ?? "")")
        keyboard.click()
        app.menuItems["Dvorak"].click()
        XCTAssertEqual(keyboard.value as? String, "Dvorak")
        XCTAssertTrue(
            sheet.staticTexts["Starts at this Mac's settings. An IPSW older than macOS 27 asks in Setup Assistant."]
                .exists)
        app.typeKey(.escape, modifierFlags: [])
    }

    // ADR-0090: an arm64 disk image by URL, with the checksum file OSMates finds beside it, and user-data chosen in the
    // open panel.
    @MainActor
    func testCreatesLinuxFromAnImageURLWithUserData() throws {
        let machine = UITestSupport.uniqueName()
        made.append(machine)
        let userData = FileManager.default.temporaryDirectory.appending(path: "\(machine)-user-data.yaml")
        try Data("#cloud-config\nruncmd:\n  - [sh, -c, \"echo ui > /var/tmp/osmates-marker\"]\n".utf8).write(
            to: userData)
        defer { try? FileManager.default.removeItem(at: userData) }
        openCreator()
        choose("linux")
        name(machine)
        let sheet = app.sheets.firstMatch
        let imageInput = app.descendants(matching: .any)["creator.imageInput"]
        UITestSupport.reveal(imageInput, in: sheet)
        imageInput.descendants(matching: .any)["URL"].click()
        let url = app.textFields["creator.imageURL"]
        UITestSupport.reveal(url, in: sheet)
        url.click()
        url.typeText(
            "https://download.opensuse.org/distribution/leap/16.0/appliances/Leap-16.0-Minimal-VM.aarch64-Cloud.qcow2")
        UITestSupport.reveal(app.textFields["creator.checksum"], in: sheet)
        let use = app.buttons["creator.useChecksum"]
        XCTAssertTrue(use.waitForExistence(timeout: 30))
        UITestSupport.reveal(use, in: sheet)
        use.click()

        UITestSupport.reveal(app.buttons["creator.chooseUserData"], in: sheet)
        app.buttons["creator.chooseUserData"].click()
        XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 5))
        app.typeKey("g", modifierFlags: [.command, .shift])
        app.typeText(userData.path + "\n")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.staticTexts["#cloud-config"].waitForExistence(timeout: 5))

        create(machine)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 1200) { UITestSupport.status(of: machine)?.state == .stopped })
    }

    @MainActor
    func testCreatesADebianMachineAndShowsItsProgress() throws {
        let machine = UITestSupport.uniqueName()
        made.append(machine)
        openCreator()
        choose("debian-13")
        name(machine)

        create(machine)

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 600) { UITestSupport.status(of: machine)?.state == .stopped })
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
        openCreator()
        choose("windows")
        name(machine)
        let sheet = app.sheets.firstMatch
        UITestSupport.reveal(app.buttons["creator.chooseFile"], in: sheet)
        app.buttons["creator.chooseFile"].click()
        XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 5))
        app.typeKey("g", modifierFlags: [.command, .shift])
        app.typeText(iso.path + "\n")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.descendants(matching: .any)["creator.fileInfo"].waitForExistence(timeout: 30))
        for field in ["creator.password", "creator.confirmation"] {
            UITestSupport.reveal(app.secureTextFields[field], in: sheet)
            app.secureTextFields[field].click()
            app.secureTextFields[field].typeText("Wrong-media-1")
        }

        create(machine)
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
        XCTAssertEqual(app.buttons["creation.resume"].label, "Choose the File and Resume…")
        XCTAssertEqual(UITestSupport.status(of: machine)?.workerProcessIdentifier, nil)
        try UITestSupport.audit(app)

        let delete = app.buttons["creation.delete"]
        UITestSupport.reveal(delete, in: app.windows["library"])
        delete.click()
        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Delete"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { !self.app.row(machine).exists })
    }

    // ADR-0117: a tiny VMX folder of a synthetic Windows disk comes in from the creator's From Another App….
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

        openCreator()
        let row = app.sheets.firstMatch.descendants(matching: .any)["creator.choice.import"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.click()
        app.buttons["creator.continue"].click()
        XCTAssertTrue(app.buttons["creator.import.saveDisc"].waitForExistence(timeout: 5))
        app.buttons["creator.import.choose"].click()
        XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 5))
        app.typeKey("g", modifierFlags: [.command, .shift])
        app.typeText(folder.path + "\n")
        app.typeKey(.return, modifierFlags: [])

        let survey = app.descendants(matching: .any)["creator.import.survey"]
        XCTAssertTrue(survey.waitForExistence(timeout: 30))
        XCTAssertTrue(app.staticTexts["B6D43842-9000-753E-9406-B310EAFA2B1E"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["creator.import.staysBehind"].exists)
        try UITestSupport.audit(app)
        let field = app.textFields["creator.import.name"]
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(machine)
        XCTAssertEqual(app.buttons["creator.create"].label, "Import")
        create(machine)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 120) { UITestSupport.status(of: machine) != nil })
        XCTAssertTrue(app.row(machine).waitForExistence(timeout: 10))
        app.row(machine).click()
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

        openCreator()
        let row = app.sheets.firstMatch.descendants(matching: .any)["creator.choice.import"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.click()
        app.buttons["creator.continue"].click()
        XCTAssertTrue(app.buttons["creator.import.choose"].waitForExistence(timeout: 5))
        app.buttons["creator.import.choose"].click()
        XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 5))
        app.typeKey("g", modifierFlags: [.command, .shift])
        app.typeText(folder.path + "\n")
        app.typeKey(.return, modifierFlags: [])

        let survey = app.descendants(matching: .any)["creator.import.survey"]
        XCTAssertTrue(survey.waitForExistence(timeout: 30))
        XCTAssertTrue(UITestSupport.text(of: survey).hasPrefix("Linux for Arm"))
        XCTAssertTrue(app.textFields["creator.import.user"].exists)
        XCTAssertFalse(app.textFields["creator.import.pastedUUID"].exists)
        try UITestSupport.audit(app)
        let user = app.textFields["creator.import.user"]
        user.click()
        user.typeText("dat")
        let field = app.textFields["creator.import.name"]
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(machine)
        create(machine)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 120) { UITestSupport.status(of: machine) != nil })
        XCTAssertTrue(app.row(machine).waitForExistence(timeout: 10))
        app.row(machine).click()
        let imported = app.descendants(matching: .any)["library.imported"]
        XCTAssertTrue(imported.waitForExistence(timeout: 10))
        XCTAssertTrue(UITestSupport.text(of: imported).hasSuffix("it keeps its MAC address."))
    }

    @MainActor
    func testTheSystemChoicesPassTheAccessibilityAudit() throws {
        openCreator()
        try UITestSupport.audit(app)
        let sheet = app.sheets.firstMatch
        UITestSupport.reveal(sheet.descendants(matching: .any)["creator.choice.import"], in: sheet)
        try UITestSupport.audit(app)
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor
    func testTheWindowsFormPassesTheAccessibilityAudit() throws {
        openCreator()
        choose("windows")
        try UITestSupport.audit(app)
        let sheet = app.sheets.firstMatch
        let note = sheet.staticTexts.matching(UITestSupport.texts("BEGINSWITH", "OSMates keeps the password"))
            .firstMatch
        UITestSupport.reveal(note, in: sheet)
        try UITestSupport.audit(app)
        app.typeKey(.escape, modifierFlags: [])
    }
}
