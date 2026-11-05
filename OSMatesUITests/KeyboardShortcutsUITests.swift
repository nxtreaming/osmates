import AppKit
import ApplicationServices
import OSMatesDomain
import XCTest

// The window's keyboard shortcuts and the Mac's system shortcuts, on the Linux test guest, whose window takes every key
// through the router as the engine's windows do (ADR-0054). Run once before OSMates is allowed in Privacy & Security >
// Device Control and Data Access and once after: the system shortcut test follows the display's accessibility value.
final class KeyboardShortcutsUITests: TestGuestWindowUITestCase {
    func keys(since mark: Int) -> [String] {
        events(since: mark).filter { $0.hasPrefix("KEY_") }
    }

    func expect(
        _ first: String, before second: String, since mark: Int, file: StaticString = #filePath, line: UInt = #line
    ) {
        let keys = keys(since: mark)
        let one = keys.firstIndex(of: first)
        XCTAssertNotNil(one, "\(keys)", file: file, line: line)
        XCTAssertLessThan(one ?? .max, keys.firstIndex(of: second) ?? -1, "\(keys)", file: file, line: line)
    }

    func typesCommandC() -> Int {
        let mark = console.count
        display.typeKey("c", modifierFlags: .command)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: mark).contains("KEY_C 0") })
        return mark
    }

    func chooseShortcuts(_ title: String) {
        let machine = openMachineMenu()
        machine.menuItems["Keyboard Shortcuts"].hover()
        machine.menuItems[title].click()
    }

    // A key as a keyboard sends it, at the HID level, where macOS handles its system shortcuts; the runner is trusted
    // for Accessibility (owner action 9).
    static func post(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) {
        let event = CGEvent(
            keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: code, keyDown: down)
        event?.flags = flags
        event?.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.05)
    }

    // Holds `modifier` and presses `key` once, as a person does.
    static func chord(_ modifier: CGKeyCode, _ flags: CGEventFlags, _ key: CGKeyCode) {
        post(modifier, down: true, flags: flags)
        post(key, down: true, flags: flags)
        post(key, down: false, flags: flags)
        Thread.sleep(forTimeInterval: 0.3)
        post(modifier, down: false, flags: [])
    }

    static let command: CGKeyCode = 0x37
    static let control: CGKeyCode = 0x3B
    static let tab: CGKeyCode = 0x30
    static let space: CGKeyCode = 0x31
    static let up: CGKeyCode = 0x7E

    func testMacStyleTurnsCommandCIntoControlC() {
        capture()

        let mark = typesCommandC()

        expect("KEY_LEFTCTRL 1", before: "KEY_C 1", since: mark)
        XCTAssertFalse(keys(since: mark).contains("KEY_LEFTMETA 1"), "\(keys(since: mark))")
    }

    func testPCStyleSendsMetaC() throws {
        try UITestSupport.osmates("vm", "set", spec.id.description, "--shortcuts", "pc")
        capture()

        let mark = typesCommandC()

        expect("KEY_LEFTMETA 1", before: "KEY_C 1", since: mark)
        XCTAssertFalse(keys(since: mark).contains("KEY_LEFTCTRL 1"), "\(keys(since: mark))")
    }

    func testSwitchingInMachineKeyboardShortcutsTakesEffectAtTheNextPress() {
        chooseShortcuts("PC Style")
        capture()
        expect("KEY_LEFTMETA 1", before: "KEY_C 1", since: typesCommandC())

        releaseWithTheChord()
        let keysMenu = window.toolbars.menuButtons["Keys"]
        keysMenu.click()
        keysMenu.menuItems["Mac Style"].click()
        capture()
        expect("KEY_LEFTCTRL 1", before: "KEY_C 1", since: typesCommandC())
    }

    func testMacStyleCommandClickIsControlClick() {
        capture()
        let mark = console.count

        XCUIElement.perform(withKeyModifiers: .command) { self.display.click() }

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: mark).contains("BTN_LEFT 0") })
        let events = events(since: mark)
        XCTAssertLessThan(
            events.firstIndex(of: "KEY_LEFTCTRL 1") ?? .max, events.firstIndex(of: "BTN_LEFT 1") ?? -1, "\(events)")
        XCTAssertFalse(events.contains("KEY_LEFTMETA 1"), "\(events)")
    }

    // WE-11: a Command held in the guest goes up when the window stops being key, here to the Force Stop alert.
    func testCommandsRoleGoesUpWhenTheWindowResignsKey() {
        capture()
        let mark = console.count

        XCUIElement.perform(withKeyModifiers: .command) {
            self.display.click()
            XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: mark).contains("KEY_LEFTCTRL 1") })
            self.chooseMachineMenu("Force Stop…")
            XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: mark).contains("KEY_LEFTCTRL 0") })
        }

        window.sheets.buttons["Cancel"].click()
    }

    // Send Keys go as named, so the Super key is KEY_LEFTMETA in either style.
    func testSendKeysItemsReachTheGuestAsNamedInBothStyles() throws {
        for style in ["mac", "pc"] {
            try UITestSupport.osmates("vm", "set", spec.id.description, "--shortcuts", style)
            let mark = console.count
            let machine = openMachineMenu()
            machine.menuItems["Send Keys"].hover()
            machine.menuItems["Windows Key"].click()
            XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: mark).contains("KEY_LEFTMETA 0") })
            XCTAssertFalse(keys(since: mark).contains("KEY_LEFTCTRL 1"), "\(style): \(keys(since: mark))")
        }
    }

    // Trusted, ⌘Tab, ⌘Space and Control-Up reach the guest, and ⌘Tab is the Mac's again once released; untrusted,
    // they stay with the Mac in a window, and captured full screen still takes ⌘Tab.
    func testSystemShortcutsFollowTheTrust() throws {
        try XCTSkipUnless(AXIsProcessTrusted(), "The test runner posts keys at the HID level (owner action 9).")
        capture()
        let workerProcess = try XCTUnwrap(status?.workerProcessIdentifier)
        let flags = CGEventFlags.maskCommand

        if displayValue?.hasSuffix("system shortcuts go to the guest") == true {
            var mark = console.count
            Self.chord(Self.command, flags, Self.tab)
            XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: mark).contains("KEY_TAB 0") })
            expect("KEY_LEFTALT 1", before: "KEY_TAB 1", since: mark)
            XCTAssertEqual(UITestSupport.frontmostProcess(), workerProcess)

            mark = console.count
            Self.chord(Self.command, flags, Self.space)
            XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: mark).contains("KEY_LEFTMETA 0") })

            mark = console.count
            Self.chord(Self.control, .maskControl, Self.up)
            XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: mark).contains("KEY_UP 0") })
            expect("KEY_LEFTCTRL 1", before: "KEY_UP 1", since: mark)

            releaseWithTheChord()
            Self.chord(Self.command, flags, Self.tab)
            XCTAssertTrue(
                UITestSupport.waitUntil(timeout: 5) { UITestSupport.frontmostProcess() != workerProcess },
                "the Mac's switcher took ⌘Tab after the release")
            worker.activate()
            return
        }

        XCTAssertEqual(displayValue, "Keyboard captured; system shortcuts stay with the Mac")
        let notice = worker.staticTexts[
            "⌘Tab, ⌘Space and Mission Control stay with the Mac. Machine > Keyboard Shortcuts > Allow System Shortcuts…"
        ]
        XCTAssertTrue(notice.waitForExistence(timeout: 2), "the capture notice's second line")
        let mark = console.count
        Self.chord(Self.command, flags, Self.tab)
        Thread.sleep(forTimeInterval: 2)
        XCTAssertFalse(keys(since: mark).contains("KEY_TAB 1"), "\(keys(since: mark))")
        XCTAssertNotEqual(UITestSupport.frontmostProcess(), workerProcess, "the Mac's switcher took ⌘Tab")
        worker.activate()

        let view = worker.menuBars.menuBarItems["View"]
        view.click()
        view.menuItems["Enter Full Screen"].click()
        Thread.sleep(forTimeInterval: 3)
        capture()
        let fullScreen = console.count
        Self.chord(Self.command, flags, Self.tab)
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 5) { self.events(since: fullScreen).contains("KEY_TAB 0") },
            "untrusted, captured in full screen: the display reads \(displayValue ?? "nothing"), the front process is "
                + "\(UITestSupport.frontmostProcess().map(String.init) ?? "none") (the worker's \(workerProcess)), the "
                + "guest got \(keys(since: fullScreen))")
        expect("KEY_LEFTALT 1", before: "KEY_TAB 1", since: fullScreen)
        releaseWithTheChord()
        worker.typeKey("f", modifierFlags: [.command, .control])
    }
}
