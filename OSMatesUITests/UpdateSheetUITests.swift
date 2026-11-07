import Foundation
import XCTest

// ADR-0093 point 17, design 4.16: the sheet's table of rows and choices, Return and Escape, and the library's pending
// view with the same rows read only, against the Debug build's TestUpdatePlan, a plan file the app serves as an earlier
// osmatesd; a drain writes its choices beside it.
final class UpdateSheetUITests: UITestCase {
    private var app: XCUIApplication!
    private var folder: URL!
    private var planFile: URL { folder.appending(path: "plan.json") }
    private var drainFile: URL { folder.appending(path: "plan.json.drain.json") }

    static let machine = "A1B2C3D4-0000-4000-8000-0000000000a1"
    static let refused = "A1B2C3D4-0000-4000-8000-0000000000a2"
    static let job = "job-0123456789ab"

    static let plan = """
        {"phase": "outdated", "room": 107374182400, "items": [
          {"id": "\(machine)", "name": "ui-debian", "kind": "machine", "library": true, "engine": false,
           "memory": 4294967296, "holds": true, "state": "running", "step": "holds"},
          {"id": "\(refused)", "name": "ui-fedora", "kind": "machine", "library": true, "engine": false,
           "memory": 4294967296, "holds": true, "state": "running", "refusal": "it is still starting",
           "step": "holds"},
          {"id": "\(job)", "name": "vm exec ui-debian", "kind": "job", "library": false, "engine": false,
           "memory": 0, "holds": true, "state": "running on ui-debian", "step": "holds"}
        ]}
        """

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "update-sheet-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(Self.plan.utf8).write(to: planFile)
        let plan = planFile.path
        app = await MainActor.run {
            let app = UITestSupport.application()
            app.launchArguments += ["-TestUpdatePlan", plan]
            app.launch()
            return app
        }
    }

    override func tearDown() async throws {
        await app?.terminate()
        try? FileManager.default.removeItem(at: folder)
    }

    @MainActor
    func testShowsOneRowPerItemWithItsChoices() throws {
        XCTAssertTrue(element("update.sheet").waitForExistence(timeout: 20))
        XCTAssertTrue(element("update.rows").exists)
        let names = [Self.machine: "ui-debian", Self.refused: "ui-fedora", Self.job: "vm exec ui-debian"]
        for (id, name) in names {
            XCTAssertEqual(UITestSupport.text(of: element("update.name.\(id)")), name, id)
        }
        XCTAssertEqual(UITestSupport.text(of: element("update.state.\(Self.machine)")), "Running")
        XCTAssertEqual(UITestSupport.text(of: element("update.state.\(Self.job)")), "running on ui-debian")
        XCTAssertEqual(element("update.choice.\(Self.machine)").value as? String, "Suspend")
        XCTAssertEqual(element("update.choice.\(Self.refused)").value as? String, "Wait")
        XCTAssertEqual(
            UITestSupport.text(of: element("update.note.\(Self.refused)")),
            "It cannot be suspended: it is still starting.")
        XCTAssertEqual(element("update.choice.\(Self.job)").value as? String, "Wait")
        XCTAssertTrue(element("update.finish").isEnabled)
    }

    @MainActor
    func testReturnFinishesWithTheDefaults() throws {
        XCTAssertTrue(element("update.sheet").waitForExistence(timeout: 20))
        app.typeKey(.return, modifierFlags: [])

        XCTAssertEqual(try drained(), [Self.machine: "suspend", Self.refused: "wait", Self.job: "wait"])
        XCTAssertTrue(element("update.sheet").waitForNonExistence(timeout: 20))
    }

    @MainActor
    func testEscapeIsLaterAndTheLibraryShowsThePendingView() throws {
        XCTAssertTrue(element("update.sheet").waitForExistence(timeout: 20))
        app.typeKey(.escape, modifierFlags: [])

        XCTAssertTrue(element("update.sheet").waitForNonExistence(timeout: 10))
        XCTAssertTrue(element("update.pending").waitForExistence(timeout: 10))
        let library = app.windows["library"].frame
        for identifier in ["update.pending", "update.finishLater"] {
            let frame = element(identifier).frame
            XCTAssertTrue(
                library.contains(frame), "\(identifier) at \(frame) is not inside the library window at \(library)")
        }
        XCTAssertTrue(element("update.name.\(Self.machine)").exists, "the same rows")
        XCTAssertFalse(element("update.choice.\(Self.machine)").exists, "read only")
        let again = element("update.finishLater")
        XCTAssertTrue(again.exists && again.isEnabled)
        again.click()
        XCTAssertTrue(element("update.sheet").waitForExistence(timeout: 10))
    }

    // inv-c: the update's link with nothing to finish opens no empty sheet.
    @MainActor
    func testTheLinkWithNothingToFinishOpensNothing() throws {
        app.terminate()
        app = UITestSupport.application()
        app.launch()
        XCTAssertTrue(app.buttons["toolbar.newMachine"].waitForExistence(timeout: 30))

        try UITestSupport.open(try XCTUnwrap(URL(string: "osmates://update")))

        XCTAssertFalse(element("update.sheet").waitForExistence(timeout: 5))
        XCTAssertFalse(element("update.pending").exists)
    }

    @MainActor
    func testAChangedChoiceIsSent() throws {
        XCTAssertTrue(element("update.sheet").waitForExistence(timeout: 20))
        let choice = element("update.choice.\(Self.job)")
        choice.click()
        app.menuItems["Cancel"].click()
        element("update.finish").click()

        XCTAssertEqual(try drained()[Self.job], "cancel")
    }

    @MainActor
    func testTheSheetPassesAnAccessibilityAudit() throws {
        XCTAssertTrue(element("update.sheet").waitForExistence(timeout: 20))
        try UITestSupport.audit(app)
    }

    @MainActor
    func testThePendingViewPassesAnAccessibilityAudit() throws {
        XCTAssertTrue(element("update.sheet").waitForExistence(timeout: 20))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(element("update.sheet").waitForNonExistence(timeout: 10))
        XCTAssertTrue(element("update.pending").waitForExistence(timeout: 10))
        try UITestSupport.audit(app)
    }

    // The choices the fixture's drain wrote.
    private func drained() throws -> [String: String] {
        let deadline = Date.now.addingTimeInterval(20)
        while !FileManager.default.fileExists(atPath: drainFile.path), Date.now < deadline {
            RunLoop.current.run(until: .now.addingTimeInterval(0.2))
        }
        return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: drainFile))
    }

    @MainActor
    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }
}
