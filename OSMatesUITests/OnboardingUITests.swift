import Foundation
import OSMatesDomain
import OSMatesPresentation
import XCTest

// The first launch: osmatesd registered without a click, one welcome sheet whose background service part shows only a
// problem, a Debian machine in one click, and a copy on a disk image that registers nothing (ADR-0106, design 4.15).
// Each test puts the person's WelcomeShown back, and the build `make uitest` registered.
final class OnboardingUITests: UITestCase {
    private var app: XCUIApplication!
    private var made: [String] = []

    private static let appURL = UITestSupport.products.appending(path: "OSMates.app")
    private static let executable = appURL.appending(path: "Contents/MacOS/OSMates")
    private static let defaults = UITestSupport.defaults

    override func setUp() async throws {
        restoresDefault(UITestSupport.appDomain, WelcomePreference.key)
        // A first run records the same build again; a test that ended before it leaves the build make uitest wrote.
        restoresDefault(UITestSupport.appDomain, "RegisteredDaemonBuild")
        let app = await MainActor.run { XCUIApplication() }
        self.app = app
        // Last in, first out: the build registering records is put back by the blocks above.
        addTeardownBlock {
            await app.terminate()
            _ = try? UITestSupport.run(Self.executable, ["--register-daemon"])
        }
        UITestSupport.SavedDefault.remove(domain: UITestSupport.appDomain, key: WelcomePreference.key)
    }

    override func tearDown() async throws {
        for name in made {
            UITestSupport.remove(name)
        }
    }

    @MainActor
    private var sheet: XCUIElement {
        app.descendants(matching: .any)["welcome.sheet"].firstMatch
    }

    @MainActor
    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    // The sheet's form scrolls; its buttons stay below it.
    @MainActor
    private func revealed(_ identifier: String) -> XCUIElement {
        let element = element(identifier)
        UITestSupport.reveal(element, in: app.sheets.firstMatch)
        return element
    }

    // `osmates status`'s process, or nil while osmatesd does not answer.
    private func daemonProcess() -> String? {
        guard let status = try? UITestSupport.osmates("status") else { return nil }
        return status.firstMatch(of: /pid (\d+)/).map { String($0.output.1) }
    }

    // osmatesd's job in this account's launchd domain, which only a registration makes; asking starts no osmatesd.
    private func hasTheJob() -> Bool {
        (try? UITestSupport.run(
            URL(filePath: "/bin/launchctl"), ["print", "gui/\(getuid())/com.osmates.OSMates.Daemon"])) != nil
    }

    private func recordedBuild() -> String? {
        (try? UITestSupport.run(Self.defaults, ["read", "com.osmates.OSMates", "RegisteredDaemonBuild"]))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Not Now with an empty library, else Done.
    @MainActor
    private func closeTheWelcome() {
        let notNow = element("welcome.notNow")
        if notNow.exists {
            notNow.click()
        } else {
            element("welcome.done").click()
        }
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !self.sheet.exists })
    }

    @MainActor
    private func help(_ item: String) {
        let help = app.menuBars.menuBarItems["Help"]
        help.click()
        help.menuItems[item].click()
    }

    @MainActor
    func testRegistersAndWelcomesOnTheFirstRun() throws {
        try UITestSupport.run(Self.executable, ["--unregister-daemon"])
        _ = try? UITestSupport.run(Self.defaults, ["delete", "com.osmates.OSMates", "RegisteredDaemonBuild"])

        app.launch()

        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { self.daemonProcess() != nil }, "osmatesd without a click")
        XCTAssertFalse(app.buttons["library.register"].exists)
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { !self.element("welcome.service").exists },
            "a registered service shows no part of its own")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { self.element("welcome.machineName").exists })
        XCTAssertNotNil(recordedBuild())

        app.typeKey(",", modifierFlags: .command)
        let general = app.toolbars.buttons["General"]
        XCTAssertTrue(general.waitForExistence(timeout: 10))
        general.click()
        XCTAssertTrue(app.staticTexts["Running"].waitForExistence(timeout: 10))
        app.typeKey("w", modifierFlags: .command)

        closeTheWelcome()
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["toolbar.newMachine"].waitForExistence(timeout: 30))
        XCTAssertFalse(sheet.waitForExistence(timeout: 5))
    }

    // One click after the image was forgotten: the sheet closes, the row shows the download, and the machine starts
    // once made, with its agent and Open in Terminal, within 10 minutes. Run it with no other machine running.
    @MainActor
    func testCreatesAndStartsTheFirstMachineInOneClick() throws {
        UITestSupport.forget(GuestImage.defaultID)
        app.launch()
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        let create = element("welcome.create")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { create.isEnabled })
        let name = UITestSupport.text(of: element("welcome.machineName"))
        XCTAssertNotNil(name.wholeMatch(of: #/[a-z0-9-]+/#), name)
        made.append(name)

        let clicked = Date.now
        create.click()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { !self.sheet.exists })
        XCTAssertTrue(app.row(name).waitForExistence(timeout: 10))
        XCTAssertTrue(element("creation.progress").waitForExistence(timeout: 10))
        XCTAssertTrue(element("creation.startsWhenReady").exists)
        var info: MachineInfo?
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 600) {
                info = try? self.info(of: name)
                return info?.status.state == .running && info?.agent?.identity != nil
            }, "\(String(describing: info))")
        let configuration = try XCTUnwrap(info?.configuration)
        XCTAssertEqual(configuration.source?.image, GuestImage.defaultID)
        XCTAssertEqual(configuration.cpuCount, 4)
        XCTAssertEqual(configuration.memorySize, 4 << 30)
        XCTAssertEqual(configuration.diskSize, 32 << 30)
        let terminal = app.buttons["toolbar.openTerminal"]
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { terminal.isEnabled })
        print("The first machine's agent answered \(Int(Date.now.timeIntervalSince(clicked))) seconds after the click.")
    }

    // A copy on a read-only disk image, on an account where nothing registered osmatesd: it says to move, registers
    // nothing, offers no machine and leaves the key unset.
    @MainActor
    func testRefusesToRegisterFromADiskImage() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "onboarding-\(UUID().uuidString)")
        let mount = folder.appending(path: "mount")
        defer {
            _ = try? UITestSupport.run(URL(filePath: "/usr/sbin/diskutil"), ["eject", mount.path], timeout: 60)
            try? FileManager.default.removeItem(at: folder)
        }
        try FileManager.default.createDirectory(at: folder.appending(path: "source"), withIntermediateDirectories: true)
        try UITestSupport.run(
            URL(filePath: "/usr/bin/ditto"), [Self.appURL.path, folder.appending(path: "source/OSMates.app").path])
        let image = folder.appending(path: "OSMates.dmg")
        try UITestSupport.run(
            URL(filePath: "/usr/sbin/diskutil"),
            [
                "image", "create", "from", "--volumeName", "OSMatesWelcome", folder.appending(path: "source").path,
                image.path,
            ],
            timeout: 300)
        try UITestSupport.run(
            URL(filePath: "/usr/sbin/diskutil"),
            ["image", "attach", "--readOnly", "--nobrowse", "--mountPoint", mount.path, image.path], timeout: 120)
        try UITestSupport.run(Self.executable, ["--unregister-daemon"])
        _ = try? UITestSupport.run(Self.defaults, ["delete", "com.osmates.OSMates", "RegisteredDaemonBuild"])
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { !self.hasTheJob() }, "launchd kept the unregistered job")

        let copy = XCUIApplication(url: mount.appending(path: "OSMates.app"))
        copy.launch()
        defer { copy.terminate() }

        let words = copy.staticTexts.containing(
            UITestSupport.texts("CONTAINS", "Move OSMates to the Applications folder")
        ).firstMatch
        XCTAssertTrue(copy.descendants(matching: .any)["welcome.sheet"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(copy.descendants(matching: .any)["welcome.service"].firstMatch.exists)
        XCTAssertTrue(words.waitForExistence(timeout: 10))
        let create = copy.descendants(matching: .any)["welcome.create"].firstMatch
        XCTAssertTrue(!create.exists || !create.isEnabled)
        XCTAssertFalse(UITestSupport.waitUntil(timeout: 5) { self.hasTheJob() }, "the copy registered osmatesd")
        XCTAssertNil(recordedBuild(), "the copy recorded a registration")

        copy.descendants(matching: .any)["welcome.notNow"].firstMatch.click()
        copy.terminate()
        XCTAssertNil(try? UITestSupport.run(Self.defaults, ["read", "com.osmates.OSMates", WelcomePreference.key]))
    }

    @MainActor
    func testReopensFromHelp() throws {
        app.launchArguments += ["-\(WelcomePreference.key)", "YES"]
        app.launch()
        XCTAssertTrue(app.buttons["toolbar.newMachine"].waitForExistence(timeout: 30))
        XCTAssertFalse(sheet.exists)
        let daemon = try XCTUnwrap(daemonProcess())

        help("Welcome to OSMates")

        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertFalse(element("welcome.service").exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5), "Escape closes it")
        XCTAssertEqual(daemonProcess(), daemon, "a reopen registers nothing again")
    }

    // ⌘N and Collect Diagnostics… close the welcome and open in its place; the close is kept.
    @MainActor
    func testAnotherSheetTakesTheWelcomesPlace() throws {
        app.launch()
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { self.element("welcome.chooseSystem").isEnabled })

        app.typeKey("n", modifierFlags: .command)

        XCTAssertTrue(app.buttons["creator.continue"].waitForExistence(timeout: 10))
        XCTAssertFalse(sheet.exists)
        app.buttons["Cancel"].firstMatch.click()

        help("Welcome to OSMates")
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        help("Collect Diagnostics…")

        XCTAssertTrue(element("diagnostics.sheet").waitForExistence(timeout: 10))
        XCTAssertFalse(sheet.exists)
        app.typeKey(.escape, modifierFlags: [])

        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["toolbar.newMachine"].waitForExistence(timeout: 30))
        XCTAssertFalse(sheet.waitForExistence(timeout: 5))
    }

    // The links are there, not followed: no browser opens. A Debug build has no Sparkle. The buttons stay in the sheet
    // while its form scrolls to the privacy part's links.
    @MainActor
    func testLinksSwitchAndAudit() throws {
        app.launch()
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        try UITestSupport.audit(app)

        let shown = [
            "welcome.agentsGuide", "welcome.noUpdates", "welcome.noReports", "welcome.privacy", "welcome.terms",
        ]
        for identifier in shown {
            XCTAssertTrue(revealed(identifier).exists, identifier)
        }
        XCTAssertEqual(UITestSupport.text(of: element("welcome.noUpdates")), "This build never checks for updates.")
        XCTAssertFalse(element("welcome.updates").exists)
        XCTAssertFalse(element("welcome.crashReports").exists, "a Debug build has no OSMatesReportsURL")
        XCTAssertFalse(element("welcome.beta").exists, "a build of another channel has no beta connection")
        let frame = app.sheets.firstMatch.frame
        XCTAssertTrue(frame.contains(element("welcome.create").frame))
        try UITestSupport.audit(app)
        closeTheWelcome()
    }

    // With osmates.com in a folder the welcome has both report switches, off; nothing is written until one is turned
    // on. The switches are in TestReports' suite for the folder (ADR-0126).
    @MainActor
    func testReportSwitchesStartOff() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "welcome-reports-\(UUID().uuidString)")
        let suite = "com.osmates.tests.\(folder.lastPathComponent)"
        addTeardownBlock {
            try? FileManager.default.removeItem(at: folder)
            _ = try? UITestSupport.run(Self.defaults, ["delete", suite])
        }
        app.launchArguments += ["-TestReportsFolder", folder.path]
        app.launch()
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        XCTAssertEqual(revealed("welcome.crashReports").value as? Int, 0)
        XCTAssertEqual(revealed("welcome.usageStatistics").value as? Int, 0)
        XCTAssertFalse(element("welcome.noReports").exists)
        closeTheWelcome()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appending(path: "Reports").path))
        for key in ["SendsCrashReports", "SendsUsageStatistics"] {
            XCTAssertNil(try? UITestSupport.run(Self.defaults, ["read", suite, key]), key)
        }
    }

    // With osmates.com in a folder a Debug build is a beta (ADR-0154): its connection is in the updates part, its
    // request for crash reports in the privacy part.
    @MainActor
    func testABetaConnectsFromTheWelcome() throws {
        let beta = FileManager.default.temporaryDirectory.appending(path: "welcome-beta-\(UUID().uuidString)")
        let reports = FileManager.default.temporaryDirectory.appending(path: "welcome-reports-\(UUID().uuidString)")
        let suite = "com.osmates.tests.\(reports.lastPathComponent)"
        addTeardownBlock {
            try? FileManager.default.removeItem(at: beta)
            try? FileManager.default.removeItem(at: reports)
            _ = try? UITestSupport.run(Self.defaults, ["delete", suite])
        }
        try FileManager.default.createDirectory(at: beta, withIntermediateDirectories: true)
        app.launchArguments += ["-TestBetaFolder", beta.path, "-TestReportsFolder", reports.path]
        app.launch()
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        XCTAssertTrue(revealed("welcome.betaCrashReports").exists)
        XCTAssertEqual(revealed("welcome.crashReports").value as? Int, 0)
        let connect = element("welcome.beta.connect")
        XCTAssertTrue(connect.waitForExistence(timeout: 10))
        UITestSupport.reveal(connect, in: app.sheets.firstMatch)
        try UITestSupport.audit(app)

        try Data(#"{"name":"tester","access":"active"}"#.utf8).write(to: beta.appending(path: "me.json"))
        connect.click()
        XCTAssertTrue(element("welcome.beta.disconnect").waitForExistence(timeout: 10))
        XCTAssertEqual(UITestSupport.text(of: element("welcome.beta.status")), "Beta updates: connected as tester")
        XCTAssertTrue(FileManager.default.fileExists(atPath: beta.appending(path: "token").path))
        closeTheWelcome()
    }

    private func info(of name: String) throws -> MachineInfo {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(
            MachineInfo.self, from: Data(UITestSupport.osmates("vm", "info", name, "--json").utf8))
    }
}
