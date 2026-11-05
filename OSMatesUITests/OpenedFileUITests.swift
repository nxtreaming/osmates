import AppKit
import OSMatesDomain
import OSMatesPresentation
import XCTest

// A file dragged from Finder onto the library, the creator or the Dock, or opened with OSMates, opens the creator of
// its kind with that file, and nothing is made before Create (ADR-0122). Run with no machine running: the Downloads
// reset refuses while a machine serves shares, and the Dock test needs one OSMates tile.
final class OpenedFileUITests: UITestCase {
    private var app: XCUIApplication!
    private var folder: URL!
    private var made: [String] = []
    private var started = Date.now

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "opened-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        started = Date.now
        app = await UITestSupport.application()
    }

    override func tearDown() async throws {
        await app?.terminate()
        for name in made {
            UITestSupport.remove(name)
        }
        try? FileManager.default.removeItem(at: folder)
    }

    // `make uitest` passes the variable on empty when it is not set.
    private static func file(_ variable: String) -> String? {
        ProcessInfo.processInfo.environment[variable].flatMap { $0.isEmpty ? nil : $0 }
    }

    // 4 MiB of zeros named as an IPSW: macOS tells it by its type alone, as the app does.
    private func fakeIPSW(in directory: URL? = nil, named name: String = "fake.ipsw") throws -> URL {
        let url = (directory ?? folder).appending(path: name)
        try Data(count: 4 << 20).write(to: url)
        return url
    }

    private func notes() throws -> URL {
        let url = folder.appending(path: "notes.txt")
        try Data("notes\n".utf8).write(to: url)
        return url
    }

    @MainActor
    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    @MainActor
    private var library: XCUIElement {
        app.windows["OSMates"].firstMatch
    }

    @MainActor
    private func waitForTheLibrary() {
        let newMachine = app.buttons["toolbar.newMachine"]
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { newMachine.exists && newMachine.isEnabled })
    }

    // The creator's form for macOS from an IPSW file, with the file on its row and its size.
    @MainActor
    private func expectTheMacOSForm(with name: String, timeout: TimeInterval = 10) {
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: timeout))
        XCTAssertTrue(sheet.staticTexts["macOS"].waitForExistence(timeout: timeout), "the form's header")
        XCTAssertTrue(element("creator.fileRow").staticTexts[name].waitForExistence(timeout: timeout))
        let info = element("creator.fileInfo")
        XCTAssertTrue(info.waitForExistence(timeout: 30))
        XCTAssertTrue(UITestSupport.text(of: info).contains("copied first"), UITestSupport.text(of: info))
    }

    @MainActor
    private func cancelTheCreator() {
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.sheets.firstMatch.waitForNonExistence(timeout: 5))
    }

    private func creations() throws -> [String] {
        try UITestSupport.listing().creations.map(\.name).sorted()
    }

    // The jobs that resumed the creation, which osmatesd keeps for an hour after they end.
    private func resumes(of machine: String) throws -> [JobStatus] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let jobs = try decoder.decode(
            [JobStatus].self, from: Data(UITestSupport.osmates("job", "list", "--json").utf8))
        return jobs.filter { $0.kind == .resumeCreation && $0.machine == machine }
    }

    private static let staging = FileManager.default.homeDirectoryForCurrentUser.appending(
        path: "Library/Application Support/OSMates/Machines", directoryHint: .isDirectory)

    private func stagedBundles() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: Self.staging.path)) ?? [])
            .filter { $0.hasSuffix(".creating") }.sorted()
    }

    @MainActor
    func testDraggingAnIPSWFromFinder() throws {
        let ipsw = try fakeIPSW()
        let before = try creations()
        app.launch()
        waitForTheLibrary()

        try UITestSupport.drag(ipsw, to: library.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5)))
        expectTheMacOSForm(with: ipsw.lastPathComponent)
        cancelTheCreator()

        try UITestSupport.drag(ipsw, to: element("library.sidebar"))
        expectTheMacOSForm(with: ipsw.lastPathComponent)
        cancelTheCreator()

        app.typeKey("n", modifierFlags: .command)
        XCTAssertTrue(element("creator.choice.debian-13").waitForExistence(timeout: 10))
        try UITestSupport.drag(ipsw, to: app.sheets.firstMatch)
        expectTheMacOSForm(with: ipsw.lastPathComponent)
        cancelTheCreator()

        XCTAssertEqual(try creations(), before)
    }

    @MainActor
    func testOpenWithReachesTheCreator() throws {
        let ipsw = try fakeIPSW()

        app.open(ipsw)
        expectTheMacOSForm(with: ipsw.lastPathComponent, timeout: 30)
        cancelTheCreator()
        app.terminate()

        // With the menu bar extra on, the library closed: one library window comes back with the creator.
        app = UITestSupport.launch(menuBarExtra: true)
        waitForTheLibrary()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(element("library.sidebar").waitForNonExistence(timeout: 5))
        try UITestSupport.open(ipsw)
        expectTheMacOSForm(with: ipsw.lastPathComponent)
        XCTAssertEqual(app.windows.matching(NSPredicate(format: "title == %@", "OSMates")).count, 1)
        cancelTheCreator()
        app.terminate()

        // The welcome yields to the creator, comes back after it, and is not marked shown (ADR-0106 point 1).
        restoresDefault(UITestSupport.appDomain, WelcomePreference.key)
        UITestSupport.SavedDefault.remove(domain: UITestSupport.appDomain, key: WelcomePreference.key)
        app = XCUIApplication()
        app.launch()
        let welcome = element("welcome.sheet")
        XCTAssertTrue(welcome.waitForExistence(timeout: 10))
        try UITestSupport.open(ipsw)
        expectTheMacOSForm(with: ipsw.lastPathComponent, timeout: 30)
        XCTAssertFalse(welcome.exists)
        // A file the form does not take waits, and its creator opens once the form goes, before the welcome.
        try UITestSupport.open(notes())
        XCTAssertTrue(element("creator.nextFile").waitForExistence(timeout: 10))
        element("creator.cancel").click()
        XCTAssertTrue(element("creator.nextFile").waitForNonExistence(timeout: 10), "the macOS form goes")
        let line = element("creator.openedFile")
        XCTAssertTrue(line.waitForExistence(timeout: 10))
        XCTAssertTrue(
            UITestSupport.text(of: line).hasPrefix("notes.txt is neither an ISO image nor an IPSW file"),
            UITestSupport.text(of: line))
        XCTAssertFalse(welcome.exists)
        element("creator.cancel").click()
        XCTAssertTrue(line.waitForNonExistence(timeout: 10), "the creator of notes.txt goes")
        XCTAssertTrue(welcome.waitForExistence(timeout: 10), "the welcome comes back once the creators went")
        XCTAssertNil(
            try? UITestSupport.run(UITestSupport.defaults, ["read", "com.osmates.OSMates", WelcomePreference.key]))
    }

    // Launch Services may ask once before it hands a quarantined file to an app; the guide says what it asked.
    @MainActor
    func testAQuarantinedIPSWOpens() throws {
        let ipsw = try fakeIPSW()
        try UITestSupport.quarantine(ipsw)

        try UITestSupport.open(ipsw)

        let agent = XCUIApplication(bundleIdentifier: "com.apple.coreservices.uiagent")
        let question = agent.dialogs.firstMatch
        var asked = 0
        while asked < 3, question.waitForExistence(timeout: 5) {
            asked += 1
            let words = question.staticTexts.allElementsBoundByIndex.map(UITestSupport.text(of:)).joined(separator: " ")
            print("macOS asked before opening the quarantined IPSW: \(words)")
            question.buttons["Open"].firstMatch.click()
            _ = question.waitForNonExistence(timeout: 5)
        }
        XCTAssertLessThanOrEqual(asked, 1, "at most one question")
        expectTheMacOSForm(with: ipsw.lastPathComponent, timeout: 10)
    }

    // A worker's tile reads as OSMates too, so this needs no machine running.
    @MainActor
    func testDroppingOnTheDockIcon() throws {
        let ipsw = try fakeIPSW()
        app.launch()
        waitForTheLibrary()
        let tiles = UITestSupport.dockItems(named: "OSMates")
        try XCTSkipUnless(tiles.count == 1, "The Dock shows \(tiles.count) items named OSMates; it needs one.")
        let tile = try XCTUnwrap(tiles.first)
        try XCTSkipUnless(tile.isHittable, "The Dock's OSMates item is hidden.")

        try UITestSupport.drag(ipsw, to: tile, inTheApp: false)

        expectTheMacOSForm(with: ipsw.lastPathComponent)
        cancelTheCreator()
    }

    // The Mac's room decides the second half: a creation copies the file, which the form's estimate measures first.
    @MainActor
    func testAnIPSWInDownloadsGoesThroughTheSamePath() throws {
        try UITestSupport.resetDownloadsDecisions()
        let downloads = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Downloads")
        let ipsw = try fakeIPSW(in: downloads, named: "\(UITestSupport.uniqueName("uiopen")).ipsw")
        defer { try? FileManager.default.removeItem(at: ipsw) }
        started = Date.now
        app.launch()
        waitForTheLibrary()

        try UITestSupport.drag(ipsw, to: library.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5)))
        expectTheMacOSForm(with: ipsw.lastPathComponent)
        XCTAssertEqual(try UITestSupport.privacyRequests(since: started, includingApp: true), [])

        let machine = UITestSupport.uniqueName("uiopen")
        let name = app.textFields["creator.name"]
        name.click()
        name.typeKey("a", modifierFlags: .command)
        name.typeText(machine)
        guard UITestSupport.waitUntil(timeout: 30, { self.app.buttons["creator.create"].isEnabled }) else {
            let room = UITestSupport.text(
                of: app.sheets.firstMatch.staticTexts.containing(UITestSupport.texts("CONTAINS", "available"))
                    .firstMatch)
            cancelTheCreator()
            throw XCTSkip("This Mac lacks the room to create the machine: \(room)")
        }
        made.append(machine)
        app.buttons["creator.create"].click()
        XCTAssertTrue(app.row(machine).waitForExistence(timeout: 10))
        app.row(machine).click()

        // The fake IPSW is refused once copied, as one chosen in the open panel is.
        let resume = app.buttons["creation.resume"]
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 300) { resume.exists && resume.label.hasSuffix("Resume…") })
        XCTAssertTrue(element("creation.interruption").exists)

        try UITestSupport.drag(try notes(), to: element("creation.interruption"))
        let dropped = element("creation.droppedFile")
        XCTAssertTrue(dropped.waitForExistence(timeout: 5))
        XCTAssertTrue(UITestSupport.text(of: dropped).contains("is not an IPSW file"), UITestSupport.text(of: dropped))
        XCTAssertEqual(try resumes(of: machine), [], "another kind resumes nothing")

        // The drop resumes the creation, which copies the file again and refuses it again.
        try UITestSupport.drag(ipsw, to: element("creation.interruption"))
        XCTAssertTrue(dropped.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.sheets.firstMatch.waitForExistence(timeout: 3), "no creator")
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 300) {
                let jobs = (try? self.resumes(of: machine)) ?? []
                return jobs.count == 1 && jobs.allSatisfy(\.state.isFinal)
            })
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { resume.exists && resume.label.hasSuffix("Resume…") })
        XCTAssertTrue(element("creation.interruption").exists)
        XCTAssertEqual(try UITestSupport.privacyRequests(since: started, includingApp: true), [])
    }

    // Opened with OSMates from a clone in Downloads; the form stops before Create.
    @MainActor
    func testMicrosoftsISOOpensTheWindowsForm() throws {
        let source = Self.file("OSMATES_WINDOWS_ISO")
        try XCTSkipIf(source == nil, "OSMATES_WINDOWS_ISO names Microsoft's ISO image of Windows 11 for Arm.")
        let downloads = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Downloads")
        let iso = downloads.appending(path: "\(UITestSupport.uniqueName("uiopen")).iso")
        try UITestSupport.run(URL(filePath: "/bin/cp"), ["-c", source ?? "", iso.path], timeout: 120)
        defer { try? FileManager.default.removeItem(at: iso) }
        let before = try creations()
        app.launch()
        waitForTheLibrary()

        try UITestSupport.open(iso)

        let info = element("creator.fileInfo")
        XCTAssertTrue(info.waitForExistence(timeout: 3), "the reading within 3 seconds of the open")
        for words in ["26300", "Arm64", "Windows 11 Pro", "Windows 11 Home"] {
            XCTAssertTrue(UITestSupport.text(of: info).contains(words), "\(words) in \(UITestSupport.text(of: info))")
        }
        XCTAssertTrue(element("creator.fileRow").staticTexts[iso.lastPathComponent].exists)
        let name = app.textFields["creator.name"]
        name.click()
        name.typeKey("a", modifierFlags: .command)
        name.typeText(UITestSupport.uniqueName("uiopen"))
        for field in ["creator.password", "creator.confirmation"] {
            UITestSupport.reveal(app.secureTextFields[field], in: app.sheets.firstMatch)
            app.secureTextFields[field].click()
            app.secureTextFields[field].typeText("Osmates-UI-1")
        }
        let shortfall = app.sheets.firstMatch.staticTexts.containing(UITestSupport.texts("BEGINSWITH", "Free "))
            .firstMatch
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 60) { self.app.buttons["creator.create"].isEnabled || shortfall.exists })
        app.buttons["Cancel"].firstMatch.click()
        XCTAssertTrue(app.sheets.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertEqual(try creations(), before)
    }

    @MainActor
    func testFilesWithoutAMachineStayOnTheFirstStep() throws {
        let iso = try UITestSupport.makeISO9660(in: folder)
        let before = (try creations(), stagedBundles())
        app.launch()
        waitForTheLibrary()

        try UITestSupport.open(iso)
        let line = element("creator.openedFile")
        XCTAssertTrue(line.waitForExistence(timeout: 10))
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                UITestSupport.text(of: line).contains("is not an ISO image of Windows")
            }, UITestSupport.text(of: line))
        XCTAssertTrue(element("creator.choice.debian-13").exists, "the first step stays")

        try UITestSupport.open(notes())
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 5) {
                UITestSupport.text(of: line).hasPrefix("notes.txt is neither an ISO image nor an IPSW file")
            }, UITestSupport.text(of: line))
        try UITestSupport.audit(app)
        XCTAssertEqual(try creations(), before.0)
        XCTAssertEqual(stagedBundles(), before.1)

        element("creator.choice.debian-13").click()
        app.buttons["creator.continue"].click()
        XCTAssertTrue(app.textFields["creator.name"].waitForExistence(timeout: 5))
        cancelTheCreator()
    }

    // A filled form of another kind keeps what was typed while a file waits for Previous.
    @MainActor
    func testAFormOfAnotherKindWaits() throws {
        let ipsw = try fakeIPSW()
        app.launch()
        waitForTheLibrary()
        app.typeKey("n", modifierFlags: .command)
        let windows = element("creator.choice.windows")
        XCTAssertTrue(windows.waitForExistence(timeout: 10))
        windows.click()
        app.buttons["creator.continue"].click()
        let name = app.textFields["creator.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeKey("a", modifierFlags: .command)
        name.typeText("typed")

        try UITestSupport.open(ipsw)
        XCTAssertTrue(element("creator.nextFile").waitForExistence(timeout: 10))
        XCTAssertEqual(name.value as? String, "typed")

        try UITestSupport.drag(ipsw, to: element("creator.fileRow"))
        let refusal = element("creator.fileRowRefusal")
        XCTAssertTrue(refusal.waitForExistence(timeout: 5))
        XCTAssertTrue(UITestSupport.text(of: refusal).contains("is not an ISO image"), UITestSupport.text(of: refusal))
        XCTAssertEqual(name.value as? String, "typed")

        app.buttons["Previous"].click()
        expectTheMacOSForm(with: ipsw.lastPathComponent)
        cancelTheCreator()
    }
}
