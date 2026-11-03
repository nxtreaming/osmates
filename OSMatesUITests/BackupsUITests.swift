import XCTest

// Settings > General > Backups: machine bundles stay out of Time Machine until the person turns backups on, which
// includes every bundle (ADR-0124). It runs only while backups are off, since switching them would clear an exclusion
// the person set on one bundle, and turns them off again.
final class BackupsUITests: XCTestCase {
    private var app: XCUIApplication?
    private var machine: String?
    private var switchesBack = false

    override func setUp() async throws {
        continueAfterFailure = false
        let status = try UITestSupport.osmates("status")
        try XCTSkipIf(status.contains("Time Machine: machines are backed up."), "backups are on")
        switchesBack = true
    }

    override func tearDown() async throws {
        if switchesBack {
            _ = try? UITestSupport.osmates("backups", "exclude")
        }
        await app?.terminate()
        if let machine {
            UITestSupport.remove(machine)
        }
    }

    // `tmutil isexcluded` prints [Excluded] or [Included] for a path.
    private static func isExcluded(_ path: String) throws -> Bool {
        let output = try UITestSupport.run(URL(filePath: "/usr/bin/tmutil"), ["isexcluded", path])
        XCTAssertTrue(output.contains("[Excluded]") || output.contains("[Included]"), output)
        return output.contains("[Excluded]")
    }

    // No backup runs while a test includes machines (`tmutil status` says Running = 0).
    private static func waitForNoBackup() throws {
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 60) {
                (try? UITestSupport.run(URL(filePath: "/usr/bin/tmutil"), ["status"]))?.contains("Running = 0") ?? false
            }, "a backup runs")
    }

    @MainActor
    func testTheSwitchPutsMachinesBackInBackups() throws {
        let name = UITestSupport.uniqueName("ui-backups")
        try UITestSupport.createMachine(name)
        machine = name
        let id = try XCTUnwrap(UITestSupport.listing().machines.first { $0.status.name == name }?.status.id)
        let bundle = URL.applicationSupportDirectory.appending(path: "OSMates/Machines/\(id).osmate").path
        XCTAssertTrue(try Self.isExcluded(bundle), "a new bundle is out of backups")
        try Self.waitForNoBackup()

        let app = UITestSupport.launch()
        self.app = app
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.toolbars.buttons["General"].waitForExistence(timeout: 10))
        app.toolbars.buttons["General"].click()
        let toggle = app.descendants(matching: .any)["settings.backUpMachines"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { toggle.isEnabled }, "enabled once osmatesd answers")
        XCTAssertEqual(toggle.value as? Int, 0, "off by default")
        let settings = app.windows.containing(.any, identifier: "settings.backUpMachines").firstMatch

        UITestSupport.reveal(toggle, in: settings)
        toggle.click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? Self.isExcluded(bundle)) == false })
        XCTAssertFalse(try Self.isExcluded(bundle + "/disk.img"))
        XCTAssertTrue(try UITestSupport.osmates("status").contains("Time Machine: machines are backed up."))

        UITestSupport.reveal(toggle, in: settings)
        toggle.click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? Self.isExcluded(bundle)) == true })
        XCTAssertTrue(try UITestSupport.osmates("status").contains("Time Machine: machines are left out."))
    }
}
