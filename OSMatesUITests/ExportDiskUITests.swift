import Foundation
import OSMatesDomain
import XCTest

// Machine > Export Disk… of a shut-down machine: the save panel's format, which names the file, the disk osmatesd writes
// into it with its progress in Overview's Storage, and a running machine that waits (ADR-0147 point 8).
final class ExportDiskUITests: UITestCase {
    private var app: XCUIApplication!
    private var made: [String] = []
    private var files: [URL] = []

    override func setUp() async throws {
        app = await UITestSupport.launch()
    }

    override func tearDown() async throws {
        for name in made {
            UITestSupport.remove(name)
        }
        for file in files {
            try? FileManager.default.removeItem(at: file)
        }
        await app?.terminate()
    }

    @MainActor
    private func machine() throws -> String {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.createMachine(name)
        let row = app.row(name)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        return name
    }

    @MainActor
    private func exportDisk() -> XCUIElement {
        let menu = app.menuBars.menuBarItems["Machine"]
        menu.click()
        return menu.menuItems["Export Disk…"]
    }

    @MainActor
    func testExportsAShutDownMachinesDiskAsQcow2() throws {
        let name = try machine()
        let item = exportDisk()
        XCTAssertTrue(item.isEnabled)
        item.click()
        let panel = app.descendants(matching: .any).matching(identifier: "save-panel").firstMatch
        XCTAssertTrue(panel.waitForExistence(timeout: 10))
        let fileName = panel.textFields["saveAsNameTextField"]
        XCTAssertEqual(UITestSupport.text(of: fileName), "\(name).img")
        let format = panel.popUpButtons["library.export.format"]
        XCTAssertTrue(format.waitForExistence(timeout: 5))
        UITestSupport.choose("qcow2", in: format)
        XCTAssertEqual(UITestSupport.text(of: fileName), "\(name).qcow2", "the name follows the format")
        XCTAssertFalse(panel.popUpButtons["library.export.disk"].exists, "a machine with one disk")
        try UITestSupport.audit(app)

        let file = FileManager.default.temporaryDirectory.appending(path: "\(name).qcow2")
        files.append(file)
        try UITestSupport.save(as: file, in: app)

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 600) {
                let jobs = (try? MachineOverviewUITestSupport.jobs(of: name)) ?? []
                return jobs.contains { $0.kind == .exportDisk && $0.state == .succeeded }
            }, "the export ends")
        XCTAssertTrue(
            app.descendants(matching: .any)["overview.export"].waitForNonExistence(timeout: 10),
            "Storage's progress row goes with the job")
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        XCTAssertEqual(try handle.read(upToCount: 4), Data([0x51, 0x46, 0x49, 0xFB]), "qcow2's magic")
    }

    // Storage shows the export's progress with Cancel, which removes the file the export made.
    @MainActor
    func testCancelRemovesTheFileTheExportMade() throws {
        let name = try machine()
        exportDisk().click()
        let file = FileManager.default.temporaryDirectory.appending(path: "\(name).img")
        files.append(file)
        try UITestSupport.save(as: file, in: app)

        let cancel = app.buttons["overview.export.cancel"]
        try XCTSkipUnless(cancel.waitForExistence(timeout: 30), "the export ended before its row showed")
        cancel.click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 60) { !FileManager.default.fileExists(atPath: file.path) },
            "a cancelled export removes the file it made")
        XCTAssertTrue(app.descendants(matching: .any)["overview.export"].waitForNonExistence(timeout: 10))
    }

    // A running machine's disk is exported once it is shut down: the item is disabled, not hidden.
    @MainActor
    func testARunningMachineWaits() throws {
        let name = try machine()
        try UITestSupport.osmates("vm", "start", name)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { UITestSupport.status(of: name)?.state == .running })
        let item = exportDisk()
        XCTAssertTrue(item.exists)
        XCTAssertFalse(item.isEnabled)
        app.typeKey(.escape, modifierFlags: [])
    }
}
