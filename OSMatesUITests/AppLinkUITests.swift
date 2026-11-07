import AppKit
import OSMatesDomain
import XCTest

// ADR-0079, ADR-0155.
final class AppLinkUITests: UITestCase {
    private var app: XCUIApplication!
    private var made: [String] = []

    override func setUp() async throws {
        app = await UITestSupport.application()
    }

    override func tearDown() async throws {
        for name in made {
            UITestSupport.remove(name)
        }
        await app?.terminate()
    }

    @MainActor
    private func machine() throws -> VirtualMachineID {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.createMachine(name)
        return try XCTUnwrap(UITestSupport.listing().machines.first { $0.status.name == name }?.status.id)
    }

    private func link(_ machine: VirtualMachineID, _ path: String) throws -> URL {
        try XCTUnwrap(
            URL(string: path.isEmpty ? "osmates://machine/\(machine)" : "osmates://machine/\(machine)/\(path)"))
    }

    // A cold launch from the snapshots link selects the machine in its Snapshots view; no other window opens.
    @MainActor
    func testAColdLaunchFromALinkShowsTheMachinesSnapshots() throws {
        let machine = try machine()
        app.open(try link(machine, "snapshots"))

        let library = UITestSupport.library(of: app)
        XCTAssertTrue(library.descendants(matching: .any)["snapshots.list"].waitForExistence(timeout: 30))
        XCTAssertTrue(app.row(try XCTUnwrap(made.last)).isSelected)
        XCTAssertEqual(app.windows.count, 1)
    }

    // Machine > Show in Library: the machine alone selects it, in the view it was in.
    @MainActor
    func testTheMachineLinkSelectsItInTheLibrary() throws {
        let machine = try machine()
        let name = try XCTUnwrap(made.last)
        app.launch()
        XCTAssertTrue(app.row(name).waitForExistence(timeout: 30))

        try UITestSupport.open(link(machine, ""))

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.app.row(name).isSelected })
        XCTAssertEqual(app.windows.count, 1)
    }

    // AX and the window list read a window's frame in the same coordinates, the window list in whole points.
    private func isInFront(_ frame: CGRect, of process: pid_t) -> Bool {
        guard let front = UITestSupport.frontWindow(of: process) else { return false }
        return abs(front.minX - frame.minX) <= 1 && abs(front.minY - frame.minY) <= 1
            && abs(front.width - frame.width) <= 1 && abs(front.height - frame.height) <= 1
    }

    // Each window is told by its frame as it is at the check, which the window list must give first.
    @MainActor
    func testALinkBringsTheLibraryToTheFront() throws {
        let machine = try machine()
        app.launch()
        let library = UITestSupport.library(of: app)
        let process = try XCTUnwrap(
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.osmates.OSMates").first?
                .processIdentifier)
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.toolbars.buttons["General"].waitForExistence(timeout: 10))
        let settings = app.windows.containing(.button, identifier: "General").firstMatch
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 5) { self.isInFront(settings.frame, of: process) }, "Settings is in front")

        try UITestSupport.open(link(machine, "snapshots"))

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { self.isInFront(library.frame, of: process) },
            "the library at \(library.frame) comes in front; in front is the window at "
                + "\(UITestSupport.frontWindow(of: process).map { "\($0)" } ?? "none") of the app's "
                + "\(app.windows.allElementsBoundByIndex.map { "\($0.title) \($0.frame)" })")
        XCTAssertTrue(library.descendants(matching: .any)["snapshots.list"].waitForExistence(timeout: 10))
    }

    // A pane link for an open Machine Settings window selects the pane in that window and brings it forward.
    @MainActor
    func testAPaneLinkForAnOpenSettingsWindowSelectsThePaneInFront() throws {
        let machine = try machine()
        app.open(try link(machine, "settings?pane=hardware"))
        let window = UITestSupport.machineSettingsWindow(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 30))
        let process = try XCTUnwrap(
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.osmates.OSMates").first?
                .processIdentifier)
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.toolbars.buttons["General"].waitForExistence(timeout: 10))
        let network = window.radioButtons["Shared with the Mac"]
        XCTAssertFalse(network.exists, "the Hardware pane shows")

        try UITestSupport.open(link(machine, "settings?pane=network"))

        XCTAssertTrue(network.waitForExistence(timeout: 10), "the Network pane shows")
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { self.isInFront(window.frame, of: process) },
            "the Machine Settings window at \(window.frame) comes in front; in front is the window at "
                + "\(UITestSupport.frontWindow(of: process).map { "\($0)" } ?? "none")")
        XCTAssertEqual(
            app.windows.matching(NSPredicate(format: "identifier BEGINSWITH %@", "machine-settings")).count, 1)
    }

    @MainActor
    func testAPaneLinkSelectsThePane() throws {
        let machine = try machine()
        app.open(try link(machine, "settings?pane=network"))

        XCTAssertTrue(app.radioButtons["Shared with the Mac"].waitForExistence(timeout: 30))
    }

    // Show Agent Activity and Show Recordings in a machine's window.
    @MainActor
    func testOpensAMachinesActivity() throws {
        let machine = try machine()
        app.open(try link(machine, "activity"))

        _ = UITestSupport.activityTable(of: app, timeout: 30)
        XCTAssertTrue(UITestSupport.sidebarRow("activity", in: app).isSelected)
        let name = try XCTUnwrap(made.last)
        let picker = app.popUpButtons["library.machineFilter"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        let chosen = picker.value as? String ?? ""
        XCTAssertTrue(chosen.contains(name), chosen)
    }

    @MainActor
    func testOpensAMachinesRecordings() throws {
        let machine = try machine()
        let name = try XCTUnwrap(made.last)
        _ = try self.machine()
        let other = try XCTUnwrap(made.last)
        try UITestSupport.record(on: name)
        try UITestSupport.record(on: other)

        app.open(try link(machine, "recordings"))

        XCTAssertTrue(UITestSupport.sidebarRow("recordings", in: app).waitForExistence(timeout: 30))
        XCTAssertTrue(UITestSupport.sidebarRow("recordings", in: app).isSelected)
        UITestSupport.expectRecordings(of: name, without: other, in: app)
    }

    // While OSMates is not in front, an agent's question about a machine goes to that machine's thread at the active
    // level (ADR-0110 point 10), as the app's notice log says.
    @MainActor
    func testAQuestionGoesToItsMachinesThread() throws {
        _ = try machine()
        let allowed = try XCTUnwrap(made.last)
        let other = try machine()
        let otherName = try XCTUnwrap(made.last)
        let log = FileManager.default.temporaryDirectory.appending(path: "osmates-approvals-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: log) }
        app.launchArguments += ["-TestNoticeLog", log.path]
        app.launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 30))
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        finder.activate()
        XCTAssertTrue(finder.wait(for: .runningForeground, timeout: 5))
        let session = try UITestSupport.mcpSession(on: allowed)
        defer { session.end() }

        _ = try session.start("vm_info", ["vm": otherName])

        let text = { (try? String(contentsOf: log, encoding: .utf8)) ?? "" }
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 20) { text().contains("\"thread\":\"machine-\(other)\"") })
        XCTAssertTrue(text().contains("\"level\":\"active\""), text())
        XCTAssertTrue(text().contains("\"category\":\"approval\""), text())
    }

    @MainActor
    func testAMalformedLinkChangesNothing() throws {
        let machine = try machine()
        app.launch()
        let windows = app.windows.count

        try UITestSupport.open(link(machine, "revert"))
        try UITestSupport.open(XCTUnwrap(URL(string: "osmates://machine/not-a-machine/snapshots")))

        Thread.sleep(forTimeInterval: 2)
        XCTAssertEqual(app.windows.count, windows)
        XCTAssertFalse(app.descendants(matching: .any)["snapshots.list"].exists)
        // The app takes links in order: a good one after them selects its view, so they reached the app.
        try UITestSupport.open(link(machine, "snapshots"))
        XCTAssertTrue(app.descendants(matching: .any)["snapshots.list"].waitForExistence(timeout: 30))
        XCTAssertEqual(app.windows.count, windows)
    }
}
