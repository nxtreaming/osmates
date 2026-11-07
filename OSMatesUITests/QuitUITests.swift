import AppKit
import CoreServices
import OSMatesDomain
import XCTest

// What a worker's Quit does, OSMates' `QuitChoice`, which each test sets and puts back; nil is Ask (ADR-0091).
enum QuitChoiceDefaults {
    static let domain = "com.osmates.OSMates"
    static let key = "QuitChoice"
    static let tool = URL(filePath: "/usr/bin/defaults")

    static func read() -> String? {
        (try? UITestSupport.run(tool, ["read", domain, key]))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func set(_ value: String?) {
        if let value {
            _ = try? UITestSupport.run(tool, ["write", domain, key, "-string", value])
        } else {
            _ = try? UITestSupport.run(tool, ["delete", domain, key])
        }
    }
}

extension MachineWindowUITestCase {
    var workerProcess: pid_t? {
        status?.workerProcessIdentifier
    }

    var workerEnded: Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.workerBundle).isEmpty
    }

    var sheet: XCUIElement {
        window.sheets.firstMatch
    }

    // ⌘Q reaches the menu once the keyboard is released.
    func quitFromTheKeyboard() {
        worker.typeKey("q", modifierFlags: .command)
    }

    // As the Dock's Quit does, from another process.
    func quitFromAnotherProcess() throws {
        let pid = try XCTUnwrap(workerProcess)
        XCTAssertTrue(NSRunningApplication(processIdentifier: pid)?.terminate() == true)
    }

    // A logout's quit, with its reason. macOS asks before one app sends another Apple events; the test never asks and
    // skips while the runner is not allowed to.
    func quitAsMacOSDoes() throws {
        let pid = try XCTUnwrap(workerProcess)
        let target = NSAppleEventDescriptor(processIdentifier: pid)
        let permission = target.aeDesc.map {
            AEDeterminePermissionToAutomateTarget($0, kCoreEventClass, kAEQuitApplication, false)
        }
        try XCTSkipUnless(
            permission == noErr,
            "The UI test runner may not send the worker Apple events (\(permission ?? 0)): allow it under Privacy & Security > Automation."
        )
        let event = NSAppleEventDescriptor.appleEvent(
            withEventClass: kCoreEventClass, eventID: kAEQuitApplication, targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(enumCode: kAEReallyLogOut), forKeyword: kAEQuitReason)
        _ = try event.sendEvent(options: [.noReply], timeout: 10)
    }

    func expectSuspendedAndTheWorkerGone(within timeout: TimeInterval = 60) {
        XCTAssertTrue(UITestSupport.waitUntil(timeout: timeout) { self.status?.state == .suspended })
        XCTAssertTrue(UITestSupport.waitUntil(timeout: timeout) { self.workerEnded })
    }
}

// The engine's firmware shell, which suspends in the test's folder and ignores the power button.
final class EngineQuitUITests: EngineWindowUITestCase {
    override var suspensionPlace: URL? {
        work.appending(path: "suspended", directoryHint: .isDirectory)
    }

    override func setUp() async throws {
        restoresDefault(QuitChoiceDefaults.domain, QuitChoiceDefaults.key)
        QuitChoiceDefaults.set(nil)
        try await super.setUp()
    }

    func testCommandQGoesToTheGuestWhileCaptured() {
        capture()

        display.typeKey("q", modifierFlags: .command)

        XCTAssertFalse(sheet.waitForExistence(timeout: 3), "no question while captured")
        XCTAssertEqual(status?.state, .running)
        XCTAssertFalse(workerEnded)
    }

    func testQuitAsksOnceReleasedAndCancelKeepsTheMachine() {
        capture()
        releaseWithTheChord()

        quitFromTheKeyboard()

        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertTrue(sheet.staticTexts["Suspend or shut down “\(machineName)”?"].exists)
        for button in ["Suspend", "Shut Down", "Cancel"] {
            XCTAssertTrue(sheet.buttons[button].exists, button)
        }
        let box = sheet.checkBoxes["quit.doNotAskAgain"]
        XCTAssertTrue(box.exists)
        XCTAssertEqual(box.value as? Int, 0)
        box.click()
        worker.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !self.sheet.exists })
        XCTAssertEqual(status?.state, .running)
        XCTAssertNil(QuitChoiceDefaults.read(), "Cancel stores nothing")
        capture()
        display.typeText("echo ui11-kept\n")
        expectConsole("\nui11-kept")
    }

    func testReturnSuspendsAndStartResumesTheShell() throws {
        capture()
        display.typeText("echo ui11-before\n")
        expectConsole("\nui11-before")
        releaseWithTheChord()

        quitFromTheKeyboard()
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        worker.typeKey(.return, modifierFlags: [])

        expectSuspendedAndTheWorkerGone()
        var resuming = try XCTUnwrap(spec)
        resuming.savedState = .suspension
        let url = work.appending(path: "spec.json")
        try JSONEncoder().encode(resuming).write(to: url)
        try UITestSupport.osmates("vm", "start", url.path)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { self.status?.state == .running })
        let events = try UITestSupport.osmates("vm", "events", resuming.id.description)
        XCTAssertTrue(events.contains("resumed from memory saved"), events)
        worker = XCUIApplication(url: Self.workerApp)
        XCTAssertTrue(window.waitForExistence(timeout: 30))
        capture()
        display.typeText("echo ui11-after\n")
        expectConsole("\nui11-after")
    }

    // The firmware ignores the power button, so the stop turns it off after the guest's 30 seconds.
    func testDoNotAskAgainStoresTheChoice() {
        capture()
        releaseWithTheChord()
        quitFromTheKeyboard()
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))

        sheet.checkBoxes["quit.doNotAskAgain"].click()
        sheet.buttons["Shut Down"].click()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { self.status?.state == .stopped })
        XCTAssertEqual(QuitChoiceDefaults.read(), "shutDown")
    }

    // B-D27: Do Not Ask Again keeps the choice only once the machine ended its way. A place for the memory that holds a
    // file is not replaced (rename(2) refuses a folder that is not empty), so the first suspend fails, which keeps the
    // machine and stores nothing; with the place free, the same answer suspends and is kept. teardown removes the place
    // with the test's folder.
    func testOnlyASuspendThatEndsKeepsTheChoice() throws {
        let place = try XCTUnwrap(suspensionPlace)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        try Data().write(to: place.appending(path: "taken"))
        capture()
        releaseWithTheChord()
        quitFromTheKeyboard()
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))

        sheet.checkBoxes["quit.doNotAskAgain"].click()
        sheet.buttons["Suspend"].click()

        XCTAssertTrue(
            window.sheets.staticTexts.matching(UITestSupport.texts("==", "“\(machineName)” could not be suspended"))
                .firstMatch.waitForExistence(timeout: 60))
        XCTAssertNil(QuitChoiceDefaults.read(), "a failed suspend keeps no choice")
        XCTAssertEqual(status?.state, .running)
        worker.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !self.sheet.exists })

        try FileManager.default.removeItem(at: place)
        quitFromTheKeyboard()
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        let box = sheet.checkBoxes["quit.doNotAskAgain"]
        XCTAssertEqual(box.value as? Int, 0, "each question starts unticked")
        box.click()
        sheet.buttons["Suspend"].click()

        expectSuspendedAndTheWorkerGone()
        XCTAssertEqual(QuitChoiceDefaults.read(), "suspend")
    }

    func testTheSettingSuspendsWithoutAsking() {
        QuitChoiceDefaults.set("suspend")
        capture()
        releaseWithTheChord()

        quitFromTheKeyboard()

        XCTAssertFalse(sheet.waitForExistence(timeout: 2), "no question")
        expectSuspendedAndTheWorkerGone()
    }

    func testAnotherProcesssQuitAsksWithoutTheFocus() throws {
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        finder.activate()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { UITestSupport.frontmostProcess() != self.workerProcess })

        try quitFromAnotherProcess()

        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        if UITestSupport.frontmostProcess() == workerProcess {
            // Whether the worker took the request for the Dock's, which activates, or another process's.
            let asked = ((try? UITestSupport.osmates("vm", "logs", spec.id.description, "--source", "worker")) ?? "")
                .split(separator: "\n").filter { $0.contains("Asked to quit") || $0.contains("became active") }
            XCTFail("the question took the focus; the worker's log: \(asked.suffix(10))")
        }
        worker.activate()
        sheet.buttons["Cancel"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !self.sheet.exists })
        XCTAssertEqual(status?.state, .running)
    }

    func testASecondQuitKeepsOneQuestion() throws {
        capture()
        releaseWithTheChord()
        quitFromTheKeyboard()
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))

        try quitFromAnotherProcess()
        Thread.sleep(forTimeInterval: 2)

        XCTAssertEqual(window.sheets.count, 1)
        sheet.buttons["Cancel"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !self.sheet.exists })
        quitFromTheKeyboard()
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        sheet.buttons["Suspend"].click()
        expectSuspendedAndTheWorkerGone()
    }

    func testAStopWhileAskingEndsTheWorker() throws {
        capture()
        releaseWithTheChord()
        quitFromTheKeyboard()
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))

        try UITestSupport.osmates("vm", "stop", spec.id.description, "--force")

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { self.workerEnded })
        XCTAssertEqual(status?.state, .stopped)
    }

    func testAQuitFromMacOSDoesNotAsk() throws {
        try quitAsMacOSDoes()

        XCTAssertFalse(sheet.waitForExistence(timeout: 2), "no question at a logout")
        expectSuspendedAndTheWorkerGone()
        // The worker is gone, so its lines come from the Mac's log rather than `vm logs`.
        let log = try UITestSupport.run(
            URL(filePath: "/usr/bin/log"),
            [
                "show", "--last", "5m", "--style", "compact", "--predicate",
                "subsystem == \"com.osmates.OSMates\" AND category == \"worker\"",
            ])
        XCTAssertTrue(log.contains("Asked to quit from macOS: reason rlgo"), String(log.suffix(3000)))
    }

    func testALogoutWhileAskingTakesOver() throws {
        capture()
        releaseWithTheChord()
        quitFromTheKeyboard()
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))

        try quitAsMacOSDoes()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { !self.sheet.exists })
        expectSuspendedAndTheWorkerGone()
    }

    // ADR-0048 point 2: closing hides a running machine's window and asks nothing.
    func testClosingTheWindowOnlyHidesIt() throws {
        let pid = try XCTUnwrap(workerProcess)
        window.buttons[XCUIIdentifierCloseWindow].click()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { UITestSupport.windowsOnScreen(of: pid).isEmpty })
        XCTAssertFalse(sheet.exists)
        XCTAssertEqual(status?.state, .running)
        // The worker stays active without a window; the library's Show Window activates it from another app.
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        finder.activate()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { UITestSupport.frontmostProcess() != pid })
        worker.activate()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !UITestSupport.windowsOnScreen(of: pid).isEmpty })
    }

    func testTheQuestionPassesTheAccessibilityAudit() throws {
        capture()
        releaseWithTheChord()
        quitFromTheKeyboard()
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))

        try UITestSupport.audit(worker)

        worker.typeKey(.escape, modifierFlags: [])
    }
}

// The Linux test guest from a spec without a suspension place, which cannot suspend.
final class TestGuestQuitUITests: TestGuestWindowUITestCase {
    override func setUp() async throws {
        restoresDefault(QuitChoiceDefaults.domain, QuitChoiceDefaults.key)
        QuitChoiceDefaults.set(nil)
        try await super.setUp()
    }

    func testAMachineThatCannotSuspendOffersOnlyShutDown() {
        capture()
        releaseWithTheChord()

        quitFromTheKeyboard()

        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertTrue(sheet.staticTexts["Shut down “\(machineName)”?"].exists)
        let text = sheet.staticTexts.matching(UITestSupport.texts("CONTAINS", "names no place for its memory"))
        XCTAssertTrue(text.firstMatch.exists)
        XCTAssertTrue(sheet.buttons["Shut Down"].exists && sheet.buttons["Cancel"].exists)
        XCTAssertFalse(sheet.buttons["Suspend"].exists)
        XCTAssertFalse(sheet.checkBoxes.firstMatch.exists, "no choice is made here")
        worker.typeKey(.return, modifierFlags: [])
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(sheet.exists, "Return does nothing")
        worker.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !self.sheet.exists })
        XCTAssertEqual(status?.state, .running)
    }

    func testShutDownFromTheQuestionStopsIt() {
        capture()
        releaseWithTheChord()
        quitFromTheKeyboard()
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))

        sheet.buttons["Shut Down"].click()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { self.status?.state == .stopped })
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { self.workerEnded })
    }
}

// The test guest with a place for its memory. Its display's USB keyboard and pointer need the guest's driver, and it
// has no agent to say it has one, so it cannot suspend (ADR-0079 point 13).
final class TestGuestMemoryQuitUITests: TestGuestWindowUITestCase {
    override var suspensionPlace: URL? {
        work.appending(path: "suspended", directoryHint: .isDirectory)
    }

    override func setUp() async throws {
        restoresDefault(QuitChoiceDefaults.domain, QuitChoiceDefaults.key)
        QuitChoiceDefaults.set(nil)
        try await super.setUp()
    }

    func testAMachineWhoseMemoryIsRefusedOffersOnlyShutDown() {
        capture()
        releaseWithTheChord()

        quitFromTheKeyboard()

        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertTrue(sheet.staticTexts["Shut down “\(machineName)”?"].exists)
        let text = sheet.staticTexts.matching(UITestSupport.texts("CONTAINS", "its guest agent has not told"))
        XCTAssertTrue(text.firstMatch.exists)
        XCTAssertTrue(sheet.buttons["Shut Down"].exists && sheet.buttons["Cancel"].exists)
        XCTAssertFalse(sheet.buttons["Suspend"].exists)
        XCTAssertFalse(sheet.checkBoxes.firstMatch.exists, "no choice is made here")
        worker.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !self.sheet.exists })
        XCTAssertEqual(status?.state, .running)
    }
}

// The Linux test guest without a display, as the library's Linux machines are: its worker asks in an alert.
final class HeadlessQuitUITests: MachineWindowUITestCase {
    override func setUp() async throws {
        restoresDefault(QuitChoiceDefaults.domain, QuitChoiceDefaults.key)
        QuitChoiceDefaults.set(nil)
        try await super.setUp()
        let guest = try XCTUnwrap(
            ProcessInfo.processInfo.environment["OSMATES_TEST_GUEST"].flatMap { $0.isEmpty ? nil : URL(filePath: $0) },
            "make uitest names the test guest in OSMATES_TEST_GUEST")
        try start(
            VirtualMachineSpec(
                name: UITestSupport.uniqueName("uiheadless"), cpuCount: 1, memorySize: 512 << 20,
                boot: .linuxKernel(
                    LinuxKernelBoot(
                        kernel: guest.appending(path: "Image"),
                        initialRamdisk: guest.appending(path: "initramfs.cpio.gz"),
                        commandLine: "console=hvc0")),
                serialConsoleLog: work.appending(path: "console.log")),
            waitsForWindow: false)
    }

    var alert: XCUIElement {
        worker.dialogs.firstMatch
    }

    func testAHeadlessMachineAsksInAnAlert() throws {
        worker.activate()

        quitFromTheKeyboard()

        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["Shut down “\(machineName)”?"].exists)
        XCTAssertTrue(alert.buttons["Shut Down"].exists && alert.buttons["Cancel"].exists)
        alert.buttons["Cancel"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !self.alert.exists })
        XCTAssertEqual(status?.state, .running)
        XCTAssertFalse(workerEnded)

        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        finder.activate()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { UITestSupport.frontmostProcess() != self.workerProcess })
        try quitFromAnotherProcess()
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertNotEqual(UITestSupport.frontmostProcess(), workerProcess, "the alert takes no focus")
        try UITestSupport.osmates("vm", "stop", spec.id.description, "--force")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { self.workerEnded })
    }
}

// Settings > General chooses what a machine's Quit does.
final class QuitSettingsUITests: UITestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        restoresDefault(QuitChoiceDefaults.domain, QuitChoiceDefaults.key)
        QuitChoiceDefaults.set(nil)
        app = await UITestSupport.launch()
    }

    override func tearDown() async throws {
        await app?.terminate()
    }

    @MainActor
    private func openGeneral() -> XCUIElement {
        app.typeKey(",", modifierFlags: .command)
        let general = app.toolbars.buttons["General"]
        XCTAssertTrue(general.waitForExistence(timeout: 10))
        general.click()
        let picker = app.descendants(matching: .any)["settings.quitChoice"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        UITestSupport.reveal(picker, in: app.windows.containing(.any, identifier: "settings.quitChoice").firstMatch)
        return picker
    }

    @MainActor
    func testGeneralPaneChoosesWhatQuitDoes() {
        let picker = openGeneral()
        XCTAssertEqual(picker.value as? String, "Ask")

        picker.click()
        app.menuItems["Suspend"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { QuitChoiceDefaults.read() == "suspend" })

        picker.click()
        app.menuItems["Ask"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { QuitChoiceDefaults.read() == "ask" })
    }

    @MainActor
    func testGeneralPanePassesTheAccessibilityAudit() throws {
        _ = openGeneral()

        try UITestSupport.audit(app, window: app.windows.containing(.any, identifier: "settings.quitChoice").firstMatch)
    }
}
