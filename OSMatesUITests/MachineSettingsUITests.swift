import OSMatesDomain
import XCTest

// A machine's Settings window against the build's daemon (ADR-0079).
final class MachineSettingsUITests: XCTestCase {
    private var app: XCUIApplication!
    private var made: [String] = []

    override func setUp() async throws {
        continueAfterFailure = false
        app = await UITestSupport.launch()
    }

    override func tearDown() async throws {
        for name in made {
            UITestSupport.remove(name)
        }
        await app?.terminate()
    }

    @MainActor
    private func settingsWindow(of name: String? = nil) throws -> (name: String, window: XCUIElement) {
        let name =
            try name
            ?? {
                let name = UITestSupport.uniqueName()
                made.append(name)
                try UITestSupport.createMachine(name)
                return name
            }()
        let row = app.row(name)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        app.menuBars.menuBarItems["Machine"].click()
        app.menuItems["Machine Settings…"].click()
        let window = app.windows.containing(.any, identifier: "settings.processors").firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        return (name, window)
    }

    @MainActor
    private func configuration(of name: String) throws -> MachineConfiguration? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(
            MachineInfo.self, from: Data(UITestSupport.osmates("vm", "info", name, "--json").utf8)
        )
        .configuration
    }

    @MainActor
    func testHardwareIsDisabledWhileRunning() throws {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.createMachine(name)
        try UITestSupport.osmates("vm", "start", name)
        let (_, window) = try settingsWindow(of: name)

        XCTAssertFalse(window.steppers["settings.processors"].isEnabled)
        XCTAssertTrue(window.staticTexts["Shut down \(name) to change its processors and memory."].exists)
    }

    @MainActor
    func testChangingProcessorsWhileStoppedReachesTheMachine() throws {
        let (name, window) = try settingsWindow()
        window.steppers["settings.processors"].incrementArrows.firstMatch.click()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? self.configuration(of: name))??.cpuCount == 5 })
        try UITestSupport.osmates("vm", "start", name, "--wait", "agent")
        XCTAssertEqual(
            try UITestSupport.osmates("vm", "exec", name, "--", "nproc").trimmingCharacters(
                in: .whitespacesAndNewlines),
            "5")
    }

    @MainActor
    func testSharedNetworkShowsTheRestartNote() throws {
        let (_, window) = try settingsWindow()
        window.outlines.cells["Network"].click()
        window.radioButtons["Shared with other machines"].click()

        XCTAssertTrue(
            window.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "new addresses")).firstMatch
                .waitForExistence(timeout: 10))
    }

    @MainActor
    func testClosingAndReopeningRestoresTheLastPane() throws {
        let (name, window) = try settingsWindow()
        window.outlines.cells["Network"].click()
        window.typeKey("w", modifierFlags: .command)

        let (_, reopened) = try settingsWindow(of: name)
        XCTAssertTrue(reopened.radioButtons["Private (NAT)"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testPanesAreReachableByKeyboard() throws {
        let (_, window) = try settingsWindow()
        window.outlines.firstMatch.click()
        for _ in 0..<4 {
            window.typeKey(.downArrow, modifierFlags: [])
        }
        XCTAssertTrue(window.steppers["settings.keep"].waitForExistence(timeout: 5))
    }
}
