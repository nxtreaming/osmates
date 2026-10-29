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
        XCTAssertTrue(window.staticTexts["Shut down \(name) to change its hardware."].exists)
        XCTAssertFalse(window.textFields["settings.processorName"].exists, "only an engine machine has one")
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

    // Machines on Virtualization.framework have no sound until LX-08 (ADR-0099).
    @MainActor
    func testLinuxMachineHasNoSoundPane() throws {
        let (_, window) = try settingsWindow()
        XCTAssertTrue(window.outlines.cells["Display"].waitForExistence(timeout: 5))
        XCTAssertFalse(window.outlines.cells["Sound"].exists)
    }

    @MainActor
    func testPanesAreReachableByKeyboard() throws {
        let (_, window) = try settingsWindow()
        window.outlines.firstMatch.click()
        for _ in 0..<5 {
            window.typeKey(.downArrow, modifierFlags: [])
        }
        XCTAssertTrue(window.steppers["settings.keep"].waitForExistence(timeout: 5))
    }

    // ST-01: the Storage pane grows a stopped machine's disk, never offers a smaller size, and is off while the machine
    // runs (ADR-0088).
    @MainActor
    func testStorageIsDisabledWhileRunning() throws {
        let name = UITestSupport.uniqueName()
        made.append(name)
        try UITestSupport.createMachine(name)
        try UITestSupport.osmates("vm", "start", name)
        let (_, window) = try settingsWindow(of: name)
        window.outlines.cells["Storage"].click()

        XCTAssertTrue(window.buttons["settings.growDisk"].waitForExistence(timeout: 5))
        XCTAssertFalse(window.buttons["settings.growDisk"].isEnabled)
        XCTAssertFalse(window.steppers["settings.diskSizeStepper"].isEnabled)
        XCTAssertTrue(window.staticTexts["Shut down \(name) to change its disk size."].exists)
    }

    @MainActor
    func testGrowsAStoppedMachinesDisk() throws {
        let (name, window) = try settingsWindow()
        window.outlines.cells["Storage"].click()
        let field = window.textFields["settings.diskSize"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, "9")
        window.buttons["settings.growDisk"].click()
        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Grow"].click()

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 30) { (try? self.configuration(of: name))??.diskSize == 9 << 30 })
        XCTAssertTrue(
            window.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "at its next start")).firstMatch
                .waitForExistence(timeout: 10))
    }

    // SF-08: the Recording pane is reachable by keyboard and off at first; Screens and Output reaches the machine, and
    // Show Recordings in Finder waits for a recording (ADR-0101).
    @MainActor
    func testRecordingPane() throws {
        let (name, window) = try settingsWindow()
        window.outlines.firstMatch.click()
        for _ in 0..<6 {
            window.typeKey(.downArrow, modifierFlags: [])
        }
        let picker = window.popUpButtons["settings.recording"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        XCTAssertEqual(picker.value as? String, "Off")
        XCTAssertFalse(window.buttons["settings.showRecordings"].isEnabled)

        picker.click()
        app.menuItems["Screens and Output"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? self.configuration(of: name))??.recording == .on })
        XCTAssertTrue(try UITestSupport.osmates("vm", "info", name).contains("Recording: screens and output,"))
        XCTAssertFalse(window.buttons["settings.showRecordings"].isEnabled, "no agent's session was recorded yet")

        picker.click()
        app.menuItems["Screens, Output and Video"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { (try? self.configuration(of: name))??.recording == .video })
        XCTAssertTrue(try UITestSupport.osmates("vm", "info", name).contains("Recording: screens, output and video,"))
    }

    @MainActor
    func testASmallerSizeIsNotOffered() throws {
        let (name, window) = try settingsWindow()
        window.outlines.cells["Storage"].click()
        let field = window.textFields["settings.diskSize"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        window.steppers["settings.diskSizeStepper"].decrementArrows.firstMatch.click()
        XCTAssertEqual(field.value as? String, "9")
        field.doubleClick()
        field.typeText("4\r")
        XCTAssertEqual(field.value as? String, "9")
        XCTAssertEqual(try configuration(of: name)?.diskSize, 8 << 30)
    }
}
