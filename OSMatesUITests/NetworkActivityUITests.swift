import AppKit
import OSMatesDomain
import XCTest

// SF-05's Network Access from a library machine's window: I/O > Network Access and its restart question, and the
// Network Activity window with its Allow sheet, checked against `osmates vm egress --json` (ADR-0086). Run by `make
// uitest`; the machine is deleted after.
final class NetworkActivityUITests: MachineWindowUITestCase {
    override func setUp() async throws {
        try await super.setUp()
        let name = UITestSupport.uniqueName()
        machineName = name
        try UITestSupport.createMachine(name, display: true)
        try UITestSupport.osmates("vm", "start", name, "--wait", "agent")
        let listed = try XCTUnwrap(UITestSupport.status(of: name))
        spec = VirtualMachineSpec(
            id: listed.id, name: name, cpuCount: 1, memorySize: 1,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/dev/null"))))
        worker = XCUIApplication(url: Self.workerApp)
        try UITestSupport.require(window.waitForExistence(timeout: 30), "\(name)'s window")
        worker.activate()
    }

    override func tearDown() async throws {
        let name = machineName
        try await super.tearDown()
        if !name.isEmpty {
            UITestSupport.remove(name)
        }
    }

    func egress() throws -> EgressStatus {
        try EgressReading.status(of: machineName)
    }

    func chooseNetworkAccess(_ title: String) {
        ioSubmenu("Network Access").menuItems[title].click()
    }

    var activityWindow: XCUIElement {
        worker.windows["\(machineName) Network Activity"]
    }

    func openNetworkActivity() {
        chooseNetworkAccess("Show Network Activity")
        XCTAssertTrue(activityWindow.waitForExistence(timeout: 10), "the Network Activity window")
    }

    // An allowlist takes effect once OSMates restarts the machine, in a new worker with its own window.
    func restartLimited(allowing rules: [String] = []) throws {
        var arguments = ["vm", "egress", machineName, "--mode", "allowlist"]
        for rule in rules {
            arguments += ["--allow", rule]
        }
        try UITestSupport.run(UITestSupport.cli, arguments)
        try UITestSupport.osmates("vm", "restart", machineName)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 180) { (try? self.egress())?.run == .filtered })
        worker = XCUIApplication(url: Self.workerApp)
        try UITestSupport.require(window.waitForExistence(timeout: 30), "\(machineName)'s window after the restart")
        worker.activate()
    }

    // The machine reaches for a name no rule allows; curl's failure is the point.
    func reach(_ host: String) {
        _ = try? UITestSupport.osmates("vm", "exec", machineName, "--", "curl", "-sS", "-m", "5", "https://\(host)/")
    }

    func testTheIOMenusRadioItemsFollowTheCommandLine() throws {
        try UITestSupport.osmates("vm", "egress", machineName, "--mode", "blocked")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? self.egress())?.policy.mode == .blocked })

        let menu = ioSubmenu("Network Access")
        XCTAssertEqual(menu.menuItems["Blocked"].value as? String, "selected")
        XCTAssertTrue(menu.menuItems["Show Network Activity"].exists)
        XCTAssertTrue(menu.menuItems["Edit Allowed Destinations…"].isEnabled)
        worker.typeKey(.escape, modifierFlags: [])
    }

    // Restart Later turns the network off until OSMates restarts the machine, which the subtitle says; Machine >
    // Restart then puts the allowlist in force.
    func testAnAllowlistFromTheIOMenuAsksAndRestartLaterTurnsTheNetworkOff() throws {
        chooseNetworkAccess("Allowed Destinations Only")

        XCTAssertTrue(
            window.sheets.staticTexts.matching(
                UITestSupport.texts("==", "Restart “\(machineName)” to limit its network?")
            ).firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(window.sheets.buttons["Restart"].exists && window.sheets.buttons["Cancel"].exists)
        window.sheets.buttons["Restart Later"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { (try? self.egress())?.restartNeeded == true })
        XCTAssertTrue(showsSubtitle("Network Off Until Restart", within: 10))
        chooseMachineMenu("Restart")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 180) { (try? self.egress())?.run == .filtered })
        worker = XCUIApplication(url: Self.workerApp)
        XCTAssertTrue(window.waitForExistence(timeout: 30), "the window of the restarted machine")
    }

    // Cancel changes nothing; the question never limits the network without an answer.
    func testCancellingTheRestartQuestionKeepsTheNetwork() throws {
        chooseNetworkAccess("Allowed Destinations Only")
        XCTAssertTrue(window.sheets.firstMatch.waitForExistence(timeout: 5))
        worker.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !self.window.sheets.firstMatch.exists })
        XCTAssertEqual(try egress().policy.mode, .open)
    }

    // No button takes Return: programs in the machine quit (design 7.3). The question stays and the machine runs on;
    // audited while it asks, and Escape cancels.
    func testReturnLeavesTheRestartQuestionUnanswered() throws {
        chooseNetworkAccess("Allowed Destinations Only")
        let question = window.sheets.firstMatch
        XCTAssertTrue(
            question.staticTexts["Restart “\(machineName)” to limit its network?"].waitForExistence(timeout: 5))
        worker.typeKey(.return, modifierFlags: [])
        XCTAssertFalse(question.waitForNonExistence(timeout: 2), "Return answers nothing")
        XCTAssertEqual(try egress().policy.mode, .open)
        XCTAssertEqual(status?.state, .running)
        try UITestSupport.audit(worker, window: window, surface: "the machine window's restart question")
        worker.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(question.waitForNonExistence(timeout: 5))
        XCTAssertEqual(try egress().policy.mode, .open)
        XCTAssertEqual(status?.state, .running)
    }

    // On the direct path the window says what it cannot see instead of a blank table.
    func testAnOpenMachineSaysItsTrafficIsNotShown() throws {
        openNetworkActivity()
        let notLimited = "OSMates sees this machine’s traffic only while its network access is limited."
        XCTAssertTrue(
            activityWindow.staticTexts.matching(UITestSupport.texts("==", notLimited)).firstMatch
                .waitForExistence(timeout: 5))
        XCTAssertFalse(activityWindow.buttons["Allow…"].isEnabled)
    }

    // A refusal is listed as Refused with its reason; Allow… shows the rule it adds before it adds it, and Escape adds
    // nothing.
    func testAllowShowsTheRuleAndAddsItOnlyWhenAsked() throws {
        try restartLimited()
        reach("example.com")
        openNetworkActivity()

        let table = activityWindow.tables.firstMatch
        XCTAssertTrue(table.waitForExistence(timeout: 5))
        let row = table.tableRows.containing(UITestSupport.texts("==", "example.com")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "example.com's refusal")
        XCTAssertTrue(row.staticTexts.matching(UITestSupport.texts("==", "Refused")).firstMatch.exists)
        row.click()
        activityWindow.buttons["Allow…"].click()

        let sheet = activityWindow.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        let question = sheet.staticTexts.matching(UITestSupport.texts("BEGINSWITH", "Allow TCP")).firstMatch
        XCTAssertTrue(question.exists, "the sheet names the rule")
        worker.typeKey(.return, modifierFlags: [])
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(sheet.exists, "Return allows nothing")
        worker.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !sheet.exists })
        XCTAssertTrue(try egress().policy.rules.isEmpty)

        row.click()
        activityWindow.buttons["Allow…"].click()
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        sheet.buttons["Allow"].click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                (try? self.egress())?.policy.rules.map(\.description).contains { $0.contains("example.com") } == true
            })
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !sheet.exists })
    }

    // Refused shows only refusals, and a selected row the filter hides is no longer selected.
    func testTheRefusedFilterClearsAHiddenSelection() throws {
        try restartLimited(allowing: ["deb.debian.org"])
        reach("deb.debian.org")
        reach("example.com")
        openNetworkActivity()
        let table = activityWindow.tables.firstMatch
        let allowed = table.tableRows.containing(UITestSupport.texts("==", "Allowed")).firstMatch
        XCTAssertTrue(allowed.waitForExistence(timeout: 10))
        allowed.click()
        XCTAssertTrue(allowed.isSelected)

        activityWindow.radioButtons["Refused"].click()

        XCTAssertFalse(table.tableRows.containing(UITestSupport.texts("==", "Allowed")).firstMatch.exists)
        XCTAssertTrue(table.tableRows.containing(UITestSupport.texts("==", "Refused")).firstMatch.exists)
        XCTAssertEqual(table.tableRows.matching(NSPredicate(format: "selected == true")).count, 0)
        activityWindow.radioButtons["All"].click()
        XCTAssertEqual(table.tableRows.matching(NSPredicate(format: "selected == true")).count, 0)
    }

    func testTheWindowAndItsSheetPassTheAccessibilityAudit() throws {
        try restartLimited()
        reach("example.com")
        openNetworkActivity()
        try UITestSupport.audit(worker, window: activityWindow)
        let row = activityWindow.tables.firstMatch.tableRows.firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        activityWindow.buttons["Allow…"].click()
        XCTAssertTrue(activityWindow.sheets.firstMatch.waitForExistence(timeout: 5))
        try UITestSupport.audit(worker, window: activityWindow)
        worker.typeKey(.escape, modifierFlags: [])
    }
}
