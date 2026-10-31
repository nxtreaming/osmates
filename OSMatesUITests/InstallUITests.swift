import OSMatesDomain
import XCTest

// Installs through the app from files in ~/Downloads, chosen in the open panel, once per item: Windows takes about
// 25 minutes and macOS about 10. `OSMATES_WINDOWS_ISO` and `OSMATES_MACOS_IPSW` name the files. The app's and the
// workers' Downloads decisions are reset first, and each install ends with the privacy log, which must show no
// request from osmatesd or a worker (ADR-0047).
final class InstallUITests: XCTestCase {
    private var app: XCUIApplication!
    private var made: [String] = []
    private var started = Date.now

    override func setUp() async throws {
        continueAfterFailure = false
        try XCTSkipIf(
            Self.file("OSMATES_WINDOWS_ISO") == nil && Self.macOSIPSW == nil,
            "Installs run once per item, with OSMATES_WINDOWS_ISO or OSMATES_MACOS_IPSW set.")
        executionTimeAllowance = 2 * 60 * 60
        try UITestSupport.resetDownloadsDecisions()
        started = Date.now
        app = await UITestSupport.launch()
    }

    // `make uitest` passes the variable on empty when it is not set.
    private static func file(_ variable: String) -> String? {
        ProcessInfo.processInfo.environment[variable].flatMap { $0.isEmpty ? nil : $0 }
    }

    // `latest` is the integration suite's newest image, not a file in ~/Downloads.
    private static var macOSIPSW: String? {
        file("OSMATES_MACOS_IPSW").flatMap { $0 == "latest" ? nil : $0 }
    }

    override func tearDown() async throws {
        for name in made {
            UITestSupport.remove(name)
        }
        await app?.terminate()
    }

    @MainActor
    private func install(_ choice: String, file: String, password: String) throws -> String {
        let machine = UITestSupport.uniqueName(choice == "windows" ? "uiwin" : "uimac")
        made.append(machine)
        app.typeKey("n", modifierFlags: .command)
        let row = app.sheets.firstMatch.descendants(matching: .any)["creator.choice.\(choice)"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.click()
        app.buttons["creator.continue"].click()
        let name = app.textFields["creator.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeKey("a", modifierFlags: .command)
        name.typeText(machine)

        // The open panel's Go to Folder takes the file's path.
        app.buttons["creator.chooseFile"].click()
        XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 5))
        app.typeKey("g", modifierFlags: [.command, .shift])
        app.typeText(file + "\n")
        app.typeKey(.return, modifierFlags: [])

        // osmatesd learns the file's size through the descriptor the app hands it; it checks an IPSW once copied.
        let info = app.descendants(matching: .any)["creator.fileInfo"]
        XCTAssertTrue(info.waitForExistence(timeout: 30))
        XCTAssertTrue(info.label.contains("copied first"), info.label)
        app.secureTextFields["creator.password"].click()
        app.secureTextFields["creator.password"].typeText(password)
        app.secureTextFields["creator.confirmation"].click()
        app.secureTextFields["creator.confirmation"].typeText(password)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { self.app.buttons["creator.create"].isEnabled })
        app.buttons["creator.create"].click()
        XCTAssertTrue(app.row(machine).waitForExistence(timeout: 10))
        return machine
    }

    @MainActor
    func testInstallsWindowsFromAnISOInDownloads() throws {
        let iso = Self.file("OSMATES_WINDOWS_ISO")
        try XCTSkipIf(iso == nil, "OSMATES_WINDOWS_ISO names Microsoft's ISO image in ~/Downloads.")
        let machine = try install("windows", file: iso ?? "", password: "Osmates-UI-1")

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 3600) { UITestSupport.status(of: machine)?.state == .stopped })
        XCTAssertEqual(try UITestSupport.privacyRequests(since: started), [])
        try UITestSupport.osmates("vm", "start", machine, "--wait", "agent")
        XCTAssertTrue(try UITestSupport.osmates("vm", "sign-in", machine).hasPrefix("Verified"))
    }

    @MainActor
    func testInstallsMacOSFromAnIPSWInDownloads() throws {
        let ipsw = Self.macOSIPSW
        try XCTSkipIf(ipsw == nil, "OSMATES_MACOS_IPSW names an IPSW in ~/Downloads.")
        let machine = try install("macos-file", file: ipsw ?? "", password: "osmates-ui")

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 2700) { UITestSupport.status(of: machine)?.state == .stopped })
        XCTAssertEqual(try UITestSupport.privacyRequests(since: started), [])
    }

    // WG-06: the ISO dragged from a Finder window onto the creator's file row is read as one chosen in the open panel:
    // its build, Arm64, the editions OSMates names and its language, with this Mac's region, keyboards and zone. The
    // Education choice starts the creation (ADR-0115).
    @MainActor
    func testDropsAnISOOnTheFileRow() throws {
        let iso = Self.file("OSMATES_WINDOWS_ISO")
        try XCTSkipIf(iso == nil, "OSMATES_WINDOWS_ISO names Microsoft's ISO image in ~/Downloads.")
        let file = URL(filePath: iso ?? "")
        let machine = UITestSupport.uniqueName("uidrop")
        made.append(machine)
        app.typeKey("n", modifierFlags: .command)
        let row = app.sheets.firstMatch.descendants(matching: .any)["creator.choice.windows"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.click()
        app.buttons["creator.continue"].click()
        let name = app.textFields["creator.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeKey("a", modifierFlags: .command)
        name.typeText(machine)
        XCTAssertTrue(app.links["creator.downloadWindows"].exists || app.buttons["creator.downloadWindows"].exists)

        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        let open = Process()
        open.executableURL = URL(filePath: "/usr/bin/open")
        open.arguments = ["-R", file.path]
        try open.run()
        open.waitUntilExit()
        let icon = finder.windows.firstMatch.descendants(matching: .any)[file.lastPathComponent].firstMatch
        XCTAssertTrue(icon.waitForExistence(timeout: 10))
        let target = app.descendants(matching: .any)["creator.fileRow"].firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 5))
        icon.press(forDuration: 0.5, thenDragTo: target)

        let info = app.descendants(matching: .any)["creator.fileInfo"]
        XCTAssertTrue(info.waitForExistence(timeout: 30))
        for words in ["26300.9457", "Arm64", "Windows 11 Pro", "Windows 11 Home", "English"] {
            XCTAssertTrue(info.label.contains(words), "\(words) in \(info.label)")
        }
        XCTAssertTrue(app.descendants(matching: .any)["creator.region"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["creator.timeZone"].exists)
        let edition = app.popUpButtons["creator.edition"]
        XCTAssertTrue(edition.waitForExistence(timeout: 5))
        edition.click()
        app.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", "Windows 11 Education")).firstMatch.click()
        app.secureTextFields["creator.password"].click()
        app.secureTextFields["creator.password"].typeText("Osmates-UI-1")
        app.secureTextFields["creator.confirmation"].click()
        app.secureTextFields["creator.confirmation"].typeText("Osmates-UI-1")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { self.app.buttons["creator.create"].isEnabled })
        app.buttons["creator.create"].click()
        XCTAssertTrue(app.row(machine).waitForExistence(timeout: 10))
        XCTAssertEqual(try UITestSupport.privacyRequests(since: started), [])
    }
}
