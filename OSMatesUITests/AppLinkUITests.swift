import OSMatesDomain
import XCTest

// The machine window's links open the app's windows for the machine, and nothing else (ADR-0079).
final class AppLinkUITests: XCTestCase {
    private var app: XCUIApplication!
    private var made: [String] = []

    override func setUp() async throws {
        continueAfterFailure = false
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
        try XCTUnwrap(URL(string: "osmates://machine/\(machine)/\(path)"))
    }

    @MainActor
    func testAColdLaunchFromALinkOpensTheMachinesWindow() throws {
        let machine = try machine()
        app.open(try link(machine, "snapshots"))

        XCTAssertTrue(app.descendants(matching: .any)["snapshots.list"].waitForExistence(timeout: 30))
    }

    @MainActor
    func testALinkForAnOpenWindowBringsItToTheFront() throws {
        let machine = try machine()
        app.open(try link(machine, "snapshots"))
        XCTAssertTrue(app.descendants(matching: .any)["snapshots.list"].waitForExistence(timeout: 30))

        app.open(try link(machine, "snapshots"))

        XCTAssertEqual(app.windows.containing(.any, identifier: "snapshots.list").count, 1)
    }

    @MainActor
    func testAPaneLinkSelectsThePane() throws {
        let machine = try machine()
        app.open(try link(machine, "settings?pane=network"))

        XCTAssertTrue(app.radioButtons["Private (NAT)"].waitForExistence(timeout: 30))
    }

    // A machine window's Show Agent Activity and Show Recordings open the Agents window for the machine (ADR-0107
    // point 1).
    @MainActor
    func testOpensAMachinesActivity() throws {
        let machine = try machine()
        app.open(try link(machine, "activity"))

        XCTAssertTrue(app.tables["agents.activity.table"].waitForExistence(timeout: 30))
        let name = try XCTUnwrap(made.last)
        XCTAssertTrue(app.menuButtons["agents.activity.machine"].label.contains(name))
    }

    @MainActor
    func testOpensAMachinesRecordings() throws {
        let machine = try machine()
        app.open(try link(machine, "recordings"))

        let picker = app.popUpButtons["agents.recordings.machine"]
        XCTAssertTrue(app.descendants(matching: .any)["agents.section.recordings"].waitForExistence(timeout: 30))
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        XCTAssertNotEqual(picker.value as? String, "All Machines")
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
    func testAMalformedLinkOpensNoWindow() throws {
        let machine = try machine()
        app.launch()
        let windows = app.windows.count

        app.open(try link(machine, "revert"))
        app.open(try XCTUnwrap(URL(string: "osmates://machine/not-a-machine/snapshots")))

        Thread.sleep(forTimeInterval: 2)
        XCTAssertEqual(app.windows.count, windows)
    }
}
