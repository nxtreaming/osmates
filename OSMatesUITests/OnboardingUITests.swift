import Foundation
import OSMatesDomain
import OSMatesPresentation
import OSMatesStorage
import XCTest

// The first run: the Welcome window alone at launch, one decision a page, osmatesd registered on page 2's Continue, a
// first machine from the goal, and the library once the window goes (ADR-0236); a copy on a disk image asks to be moved
// and registers nothing (ADR-0213). Each test puts the person's WelcomeFinished and WelcomeGoal back, and the build
// `make uitest` registered.
final class OnboardingUITests: UITestCase {
    private var app: XCUIApplication!
    private var made: [String] = []

    private static let appURL = UITestSupport.products.appending(path: "OSMates.app")
    private static let executable = appURL.appending(path: "Contents/MacOS/OSMates")
    private static let defaults = UITestSupport.defaults

    override func setUp() async throws {
        restoresDefault(UITestSupport.appDomain, WelcomeRecord.finishedKey)
        restoresDefault(UITestSupport.appDomain, WelcomeRecord.goalKey)
        // A registration records the same build again; a test that ended before it leaves the build make uitest wrote.
        restoresDefault(UITestSupport.appDomain, "RegisteredDaemonBuild")
        let app = await MainActor.run { XCUIApplication() }
        self.app = app
        // Last in, first out: the build registering records is put back by the blocks above.
        addTeardownBlock {
            await app.terminate()
            _ = try? UITestSupport.run(Self.executable, ["--register-daemon"])
        }
        UITestSupport.SavedDefault.remove(domain: UITestSupport.appDomain, key: WelcomeRecord.finishedKey)
        UITestSupport.SavedDefault.remove(domain: UITestSupport.appDomain, key: WelcomeRecord.goalKey)
    }

    override func tearDown() async throws {
        for name in made {
            UITestSupport.remove(name)
        }
    }

    @MainActor
    private var window: XCUIElement {
        app.windows.containing(.any, identifier: "welcome.window").firstMatch
    }

    @MainActor
    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    @MainActor
    private func page(_ name: String) -> XCUIElement {
        element("welcome.page.\(name)")
    }

    @MainActor
    private var primary: XCUIElement { element("welcome.primary") }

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

    private func finished() -> Bool {
        let value = try? UITestSupport.run(Self.defaults, ["read", "com.osmates.OSMates", WelcomeRecord.finishedKey])
        return value?.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    // Through each later page with its skip, or Continue where it has none, to the last page.
    @MainActor
    private func skipToTheLastPage() {
        for _ in 0..<6 where !page("finish").exists {
            let skip = element("welcome.skip")
            if skip.exists, skip.isEnabled {
                skip.click()
            } else {
                primary.click()
            }
            XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { self.primary.isEnabled })
        }
        XCTAssertTrue(page("finish").waitForExistence(timeout: 10))
    }

    @MainActor
    private func help(_ item: String) {
        let help = app.menuBars.menuBarItems["Help"]
        help.click()
        help.menuItems[item].click()
    }

    // A first run: the welcome alone, nothing registered until page 2's Continue, then Create Later and Done, which
    // opens the library and finishes the welcome for good.
    @MainActor
    func testRegistersOnPageTwoAndEndsInTheLibrary() throws {
        try UITestSupport.run(Self.executable, ["--unregister-daemon"])
        _ = try? UITestSupport.run(Self.defaults, ["delete", "com.osmates.OSMates", "RegisteredDaemonBuild"])
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { !self.hasTheJob() }, "launchd kept the unregistered job")

        app.launch()

        XCTAssertTrue(page("start").waitForExistence(timeout: 30))
        XCTAssertFalse(UITestSupport.library(of: app).exists, "the library stays hidden while the welcome shows")
        XCTAssertFalse(element("welcome.back").isEnabled, "Back is there and off on the first page")
        element("welcome.goal.desktop").click()
        primary.click()
        XCTAssertTrue(page("service").waitForExistence(timeout: 10))
        XCTAssertFalse(hasTheJob(), "nothing registers before Continue")

        primary.click()

        XCTAssertTrue(page("machine").waitForExistence(timeout: 60), "the page goes on once the service is on")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { self.daemonProcess() != nil })
        XCTAssertNotNil(recordedBuild())
        XCTAssertEqual(
            try? UITestSupport.run(Self.defaults, ["read", "com.osmates.OSMates", WelcomeRecord.goalKey])
                .trimmingCharacters(in: .whitespacesAndNewlines), "desktop")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { self.element("welcome.machine.password").exists })
        element("welcome.skip").click()
        skipToTheLastPage()
        XCTAssertTrue(element("welcome.back").isEnabled)

        primary.click()

        XCTAssertTrue(window.waitForNonExistence(timeout: 10))
        XCTAssertTrue(UITestSupport.library(of: app).waitForExistence(timeout: 30))
        XCTAssertTrue(finished())
        app.terminate()
        app.launch()
        XCTAssertTrue(UITestSupport.library(of: app).waitForExistence(timeout: 30))
        XCTAssertFalse(window.waitForExistence(timeout: 5))
    }

    // A quit leaves the welcome to the next launch; the window's close finishes it later and opens the library, and the
    // app stays.
    @MainActor
    func testAQuitKeepsTheWelcomeAndACloseOpensTheLibrary() throws {
        app.launch()
        XCTAssertTrue(window.waitForExistence(timeout: 30))
        app.terminate()
        XCTAssertFalse(finished(), "a quit isn't a choice to skip")

        app.launch()
        XCTAssertTrue(window.waitForExistence(timeout: 30))
        window.typeKey("w", modifierFlags: .command)

        XCTAssertTrue(window.waitForNonExistence(timeout: 10))
        XCTAssertTrue(UITestSupport.library(of: app).waitForExistence(timeout: 10))
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertTrue(finished())
    }

    // Window > Library opens the library while the welcome shows.
    @MainActor
    func testTheLibraryOpensFromTheWindowMenu() throws {
        app.launch()
        XCTAssertTrue(window.waitForExistence(timeout: 30))
        app.typeKey("0", modifierFlags: .command)
        XCTAssertTrue(UITestSupport.library(of: app).waitForExistence(timeout: 10))
        XCTAssertTrue(window.exists)
    }

    // The template for agents from the agents' goal: the bar follows its creation on the later pages, and the last page
    // says when agents can use it. Run it with no other machine running.
    @MainActor
    func testCreatesTheTemplateForAgents() throws {
        UITestSupport.forget(GuestImage.defaultID)
        app.launch()
        XCTAssertTrue(page("start").waitForExistence(timeout: 30))
        element("welcome.goal.agents").click()
        primary.click()
        XCTAssertTrue(page("machine").waitForExistence(timeout: 30))
        XCTAssertTrue(element("welcome.machine.agentsForm").waitForExistence(timeout: 30))
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { self.primary.isEnabled })
        let before = Set(try UITestSupport.listing().creations.map(\.name))

        primary.click()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { !self.page("machine").exists }, "Create moves on")
        let name = try XCTUnwrap(UITestSupport.listing().creations.map(\.name).first { !before.contains($0) })
        made.append(name)
        if !page("finish").exists {
            XCTAssertTrue(element("welcome.creations").waitForExistence(timeout: 10))
        }
        skipToTheLastPage()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 600) {
                UITestSupport.text(of: self.page("finish").staticTexts.firstMatch) == "Your Agents Are Ready"
            })
    }

    // A copy on a read-only disk image, on an account where nothing registered osmatesd: before any window it asks to
    // be moved, registers nothing, and quits from its alert, leaving the welcome unfinished (ADR-0213).
    @MainActor
    func testAsksToMoveFromADiskImage() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "onboarding-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appending(path: "source"), withIntermediateDirectories: true)
        let mount = try PrivateMountPoint(in: folder)
        defer {
            _ = try? UITestSupport.run(URL(filePath: "/usr/sbin/diskutil"), ["eject", mount.url.path], timeout: 60)
            try? mount.remove()
        }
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
            ["image", "attach", "--readOnly", "--nobrowse", "--mountPoint", mount.url.path, image.path], timeout: 120)
        try UITestSupport.run(Self.executable, ["--unregister-daemon"])
        _ = try? UITestSupport.run(Self.defaults, ["delete", "com.osmates.OSMates", "RegisteredDaemonBuild"])
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { !self.hasTheJob() }, "launchd kept the unregistered job")

        let copy = XCUIApplication(url: mount.url.appending(path: "OSMates.app"))
        copy.launch()
        defer { copy.terminate() }

        let alert = copy.dialogs.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10))
        XCTAssertTrue(
            alert.staticTexts.containing(UITestSupport.texts("CONTAINS", "Move OSMates to Applications")).firstMatch
                .exists)
        XCTAssertTrue(alert.buttons["Show in Finder"].exists && alert.buttons["Quit"].exists)
        XCTAssertFalse(copy.descendants(matching: .any)["welcome.window"].firstMatch.exists)
        XCTAssertFalse(UITestSupport.waitUntil(timeout: 5) { self.hasTheJob() }, "the copy registered osmatesd")
        XCTAssertNil(recordedBuild(), "the copy recorded a registration")

        alert.buttons["Quit"].click()
        XCTAssertTrue(copy.wait(for: .notRunning, timeout: 10), "the copy did not quit")
        XCTAssertFalse(finished())
    }

    // Help > Welcome to OSMates: every page of the build in its live state, the service on without a new registration,
    // and a close that leaves the library as it was.
    @MainActor
    func testReopensFromHelpWithEveryPage() throws {
        app.launchArguments += ["-\(WelcomeRecord.finishedKey)", "YES"]
        app.launch()
        XCTAssertTrue(UITestSupport.library(of: app).waitForExistence(timeout: 30))
        XCTAssertFalse(window.exists)
        let daemon = try XCTUnwrap(daemonProcess())

        help("Welcome to OSMates")

        XCTAssertTrue(page("start").waitForExistence(timeout: 10))
        primary.click()
        XCTAssertTrue(page("service").waitForExistence(timeout: 10))
        XCTAssertTrue(element("welcome.service.on").exists)
        primary.click()
        XCTAssertTrue(page("machine").waitForExistence(timeout: 10))
        window.typeKey("[", modifierFlags: .command)
        XCTAssertTrue(page("service").waitForExistence(timeout: 10), "Command-Left Bracket goes back")
        window.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(window.waitForNonExistence(timeout: 5))
        XCTAssertEqual(daemonProcess(), daemon, "a reopen registers nothing again")
    }

    // The empty library's Get Started… opens the welcome at the first machine with the goal remembered.
    @MainActor
    func testGetStartedOpensTheFirstMachine() throws {
        try UITestSupport.run(Self.defaults, ["write", "com.osmates.OSMates", WelcomeRecord.goalKey, "agents"])
        app.launchArguments += ["-\(WelcomeRecord.finishedKey)", "YES", "-TestEmptyLibrary", "YES"]
        app.launch()
        let getStarted = element("library.getStarted")
        XCTAssertTrue(getStarted.waitForExistence(timeout: 30))

        getStarted.click()

        XCTAssertTrue(page("machine").waitForExistence(timeout: 10))
        XCTAssertTrue(element("welcome.machine.agentsForm").waitForExistence(timeout: 30))
        XCTAssertFalse(element("welcome.back").isEnabled)
        window.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(page("finish").waitForExistence(timeout: 10), "Escape is Create Later")
    }

    // With osmates.com in a folder the welcome has both report switches, off; nothing is written until one is turned
    // on. The switches are in TestReports' suite for the folder (ADR-0126). A Debug build is no beta, so it doesn't ask
    // testers for crash reports (ADR-0216). The links are there, not followed: no browser opens.
    @MainActor
    func testReportSwitchesStartOffAndEachPagePassesTheAudit() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "welcome-reports-\(UUID().uuidString)")
        let suite = "com.osmates.tests.\(folder.lastPathComponent)"
        addTeardownBlock {
            try? FileManager.default.removeItem(at: folder)
            _ = try? UITestSupport.run(Self.defaults, ["delete", suite])
        }
        app.launchArguments += ["-TestReportsFolder", folder.path, "-\(LibraryNavigation.selectionKey)", ""]
        app.launch()
        XCTAssertTrue(window.waitForExistence(timeout: 30))
        try UITestSupport.audit(app, window: window, surface: "Welcome")
        for _ in 0..<6 where !page("reports").exists {
            let skip = element("welcome.skip")
            skip.exists ? skip.click() : primary.click()
            XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { self.primary.isEnabled })
            try UITestSupport.audit(app, window: window, surface: "Welcome")
        }
        XCTAssertTrue(page("reports").exists)
        XCTAssertEqual(element("welcome.reports.crash").value as? Int, 0)
        XCTAssertEqual(element("welcome.reports.usage").value as? Int, 0)
        XCTAssertFalse(element("welcome.reports.beta").exists)
        XCTAssertTrue(element("welcome.reports.privacyPolicy").exists && element("welcome.reports.terms").exists)
        window.typeKey("w", modifierFlags: .command)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appending(path: "Reports").path))
        for key in ["SendsCrashReports", "SendsUsageStatistics"] {
            XCTAssertNil(try? UITestSupport.run(Self.defaults, ["read", suite, key]), key)
        }
    }
}
