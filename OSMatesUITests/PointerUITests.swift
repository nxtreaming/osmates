import AppKit
import ApplicationServices
import OSMatesDomain
import OSMatesTesting
import XCTest

// A Control-click posts Control first: the router's waiting Control, not the click's flag, makes it secondary.
final class VirtualizationPointerUITests: TestGuestWindowUITestCase {
    var centre: CGPoint {
        CGPoint(x: display.frame.midX, y: display.frame.midY)
    }

    func controlClick() {
        UITestSupport.postControl(isDown: true)
        UITestSupport.postClick(at: centre, flags: .maskControl)
        UITestSupport.postControl(isDown: false)
    }

    func testControlClickIsTheSecondaryClickInMacStyle() throws {
        try XCTSkipUnless(AXIsProcessTrusted(), "The runner posts events at the HID level.")
        capture()
        let mark = console.count

        controlClick()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: mark).contains("BTN_RIGHT 0") })
        let events = events(since: mark)
        XCTAssertTrue(events.contains("BTN_RIGHT 1"), "\(events)")
        XCTAssertFalse(events.contains("KEY_LEFTCTRL 1") || events.contains("BTN_LEFT 1"), "\(events)")
    }

    func testControlClickStaysCtrlClickInPCStyle() throws {
        try XCTSkipUnless(AXIsProcessTrusted(), "The runner posts events at the HID level.")
        try UITestSupport.osmates("vm", "set", spec.id.description, "--shortcuts", "pc")
        capture()
        let mark = console.count

        controlClick()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: mark).contains("BTN_LEFT 0") })
        let events = events(since: mark)
        XCTAssertLessThan(
            events.firstIndex(of: "KEY_LEFTCTRL 1") ?? .max, events.firstIndex(of: "BTN_LEFT 1") ?? -1, "\(events)")
        XCTAssertFalse(events.contains("BTN_RIGHT 1"), "\(events)")
    }

    // Option sends the waiting Control first, and the chord still releases.
    func testControlOptionStillReleasesInMacStyle() throws {
        try XCTSkipUnless(AXIsProcessTrusted(), "The runner posts events at the HID level.")
        capture()
        let mark = console.count

        UITestSupport.postModifier(0x3B, isDown: true, flags: .maskControl)
        UITestSupport.postModifier(0x3A, isDown: true, flags: [.maskControl, .maskAlternate])
        UITestSupport.postModifier(0x3B, isDown: false, flags: .maskAlternate)
        UITestSupport.postModifier(0x3A, isDown: false, flags: [])

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.displayValue == "Keyboard released" })
        let keys = Set(events(since: mark).filter { $0.hasPrefix("KEY_") })
        XCTAssertEqual(keys, ["KEY_LEFTCTRL 1", "KEY_LEFTCTRL 0", "KEY_LEFTALT 1", "KEY_LEFTALT 0"])
    }

    func testCapturePointerIsOnlyOnEngineWindows() {
        worker.menuBars.menuBarItems["Machine"].click()
        XCTAssertTrue(worker.menuBars.menuItems["Capture Keyboard"].exists)
        XCTAssertFalse(worker.menuBars.menuItems["Capture Pointer"].exists)
        worker.typeKey(.escape, modifierFlags: [])
    }
}

// A clone of OSMATES_UITEST_WINDOWS_MACHINE, deleted after: one guest at a time.
final class EnginePointerUITests: MachineWindowUITestCase {
    var clone = ""
    var recorder = ""

    override func setUp() async throws {
        try await super.setUp()
        let source = ProcessInfo.processInfo.environment["OSMATES_UITEST_WINDOWS_MACHINE"] ?? ""
        try XCTSkipIf(source.isEmpty, "OSMATES_UITEST_WINDOWS_MACHINE names a stopped Windows machine to clone")
        try XCTSkipUnless(AXIsProcessTrusted(), "The runner posts events at the HID level.")
        clone = UITestSupport.uniqueName("uiwin")
        machineName = clone
        recorder = try UITestSupport.windowsClone(of: source, named: clone)
        worker = XCUIApplication(url: Self.workerApp)
        XCTAssertTrue(window.waitForExistence(timeout: 30))
    }

    override func tearDown() async throws {
        if !clone.isEmpty {
            _ = try? UITestSupport.osmates("job", "cancel", recorder)
            UITestSupport.remove(clone)
        }
        try await super.tearDown()
    }

    var centre: CGPoint {
        CGPoint(x: display.frame.midX, y: display.frame.midY)
    }

    var lines: [String] {
        UITestSupport.recordedInput(in: clone)
    }

    func recorded(since mark: Int) -> [String] {
        Array(lines.dropFirst(mark))
    }

    func wheels(since mark: Int) -> [Int] {
        recorded(since: mark).compactMap { RecordedInput($0)?.wheel }.compactMap { wheel in
            wheel.message.split(separator: " ").last.flatMap { Int($0) }
        }
    }

    func raw(since mark: Int) -> [RecordedInput.RawMouse] {
        recorded(since: mark).compactMap(RecordedInput.RawMouse.init)
    }

    var holdsPointer: Bool {
        displayValue == "Keyboard and pointer captured"
    }

    func capturePointer() {
        capture()
        chooseMachineMenu("Capture Pointer")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.holdsPointer })
    }

    // The chord without moving the mouse.
    func chord() {
        UITestSupport.postModifier(0x3B, isDown: true, flags: .maskControl)
        UITestSupport.postModifier(0x3A, isDown: true, flags: [.maskControl, .maskAlternate])
        UITestSupport.postModifier(0x3B, isDown: false, flags: .maskAlternate)
        UITestSupport.postModifier(0x3A, isDown: false, flags: [])
    }

    // Parts of 120 with the fingers and after them, which add up to what the trackpad moved: 100 guest pixels a notch
    // at the guest's scale 1.
    func testTrackpadScrollArrivesInParts() throws {
        capture()
        let mark = lines.count
        let fingers: [Int32] = Array(repeating: -12, count: 10)
        let momentum: [Int32] = [-8, -6, -4, -2, -1]

        UITestSupport.postScroll(at: centre, points: fingers, momentum: momentum)

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.wheels(since: mark).count >= 2 })
        let wheels = wheels(since: mark)
        XCTAssertTrue(wheels.allSatisfy { abs($0) < 120 && $0 < 0 }, "\(wheels)")
        let info = try UITestSupport.osmates("vm", "info", clone)
        let shown = try XCTUnwrap(info.firstMatch(of: /Display (\d+) x (\d+) at scale (\d+)/), info)
        let (width, scale) = (try XCTUnwrap(Double(shown.output.1)), try XCTUnwrap(Double(shown.output.3)))
        let pixelsPerPoint = width / display.frame.width
        let points = Double((fingers + momentum).reduce(0, +))
        let expected = points * pixelsPerPoint / (InputAction.pixelsPerNotch * scale) * 120
        XCTAssertLessThanOrEqual(abs(Double(wheels.reduce(0, +)) - expected), 2, "\(wheels), \(expected)")
    }

    func testWheelLinesAreWholeDetents() {
        capture()
        let mark = lines.count

        UITestSupport.postWheel(at: centre, lines: -2)

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.wheels(since: mark).count >= 2 })
        XCTAssertEqual(wheels(since: mark), [-120, -120])
    }

    // WM_RBUTTONDOWN and UP, and no left Control (VK_LCONTROL, A2) in the hooks.
    func testControlClickIsTheSecondaryClick() {
        capture()
        let mark = lines.count

        UITestSupport.postControl(isDown: true)
        UITestSupport.postClick(at: centre, flags: .maskControl)
        UITestSupport.postControl(isDown: false)

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) {
                self.recorded(since: mark).contains { $0.hasPrefix("hook button 0205") }
            })
        let recorded = recorded(since: mark)
        XCTAssertTrue(recorded.contains { $0.hasPrefix("hook button 0204") }, "\(recorded)")
        XCTAssertFalse(recorded.contains { $0.hasPrefix("hook key A2 down") || $0.hasPrefix("hook button 0201") })
    }

    func testCapturePointerSendsRelativeMotion() {
        capturePointer()
        let mark = lines.count

        for _ in 0..<5 {
            UITestSupport.postMove(deltaX: 10, deltaY: 0, at: centre)
        }
        UITestSupport.postClick(at: centre)

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { self.raw(since: mark).contains { $0.buttonFlags & 1 != 0 } })
        let raw = raw(since: mark)
        let mouse = raw.filter { $0.isFrom(product: "0006") }
        XCTAssertTrue(mouse.allSatisfy(\.isRelative) && mouse.reduce(0) { $0 + $1.deltaX } > 0, "\(raw)")
        XCTAssertFalse(raw.contains { $0.isFrom(product: "0002") }, "nothing from the tablet")
        XCTAssertTrue(mouse.contains { $0.buttonFlags & 1 != 0 }, "the click comes from the mouse")
        XCTAssertTrue(recorded(since: mark).contains { $0.hasPrefix("hook button 0201") })
    }

    func testAResizeWhileHeldKeepsInputOnTheMouse() {
        capturePointer()
        worker.menuBars.menuBarItems["Window"].click()
        worker.menuBars.menuItems["Zoom"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.holdsPointer })
        let mark = lines.count

        UITestSupport.postMove(deltaX: 0, deltaY: 10, at: centre)
        UITestSupport.postClick(at: centre)

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { !self.raw(since: mark).isEmpty })
        let raw = raw(since: mark)
        XCTAssertTrue(raw.allSatisfy { $0.isFrom(product: "0006") }, "\(raw)")
        XCTAssertTrue(holdsPointer, "the window stays key")
    }

    func testTheChordGivesThePointerBack() {
        capturePointer()

        chord()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.displayValue == "Keyboard released" })
        capture()
        let mark = lines.count
        UITestSupport.postMove(deltaX: 5, deltaY: 5, at: CGPoint(x: centre.x + 40, y: centre.y + 20))
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { !self.raw(since: mark).isEmpty })
        let raw = raw(since: mark)
        XCTAssertTrue(raw.allSatisfy { $0.isFrom(product: "0002") && !$0.isRelative }, "\(raw)")
    }

    // The Mac's pointer within 2 points of the guest's cursor, as GetCursorPos last put it on the guest's screen.
    func testTheReleaseLeavesTheMacPointerOnTheGuestsCursor() throws {
        capturePointer()
        let mark = lines.count
        for _ in 0..<5 {
            UITestSupport.postMove(deltaX: 20, deltaY: 10, at: centre)
        }
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.raw(since: mark).count >= 5 })
        let cursor = try XCTUnwrap(raw(since: mark).last?.cursor)

        chord()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.displayValue == "Keyboard released" })
        let frame = display.frame
        let aspect = Double(cursor.width) / Double(cursor.height)
        let image =
            frame.width / frame.height > aspect
            ? CGRect(
                x: frame.midX - frame.height * aspect / 2, y: frame.minY, width: frame.height * aspect,
                height: frame.height)
            : CGRect(
                x: frame.minX, y: frame.midY - frame.width / aspect / 2, width: frame.width,
                height: frame.width / aspect)
        let expected = CGPoint(
            x: image.minX + (Double(cursor.x) + 0.5) / Double(cursor.width) * image.width,
            y: image.minY + (Double(cursor.y) + 0.5) / Double(cursor.height) * image.height)
        let location = try XCTUnwrap(UITestSupport.pointerLocation)
        XCTAssertLessThanOrEqual(hypot(location.x - expected.x, location.y - expected.y), 2, "\(location), \(expected)")
    }

    // ⌃⌘P reaches the menu while the keyboard is captured, in Mac Style.
    func testControlCommandPHoldsAgainWhileCaptured() {
        capturePointer()
        chooseMachineMenu("Release Pointer")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.displayValue?.hasPrefix("Keyboard captured") == true })

        display.typeKey("p", modifierFlags: [.control, .command])

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.holdsPointer })
    }

    func testMotionSpoilsTheChordWhileHeld() {
        capturePointer()

        UITestSupport.postModifier(0x3B, isDown: true, flags: .maskControl)
        UITestSupport.postModifier(0x3A, isDown: true, flags: [.maskControl, .maskAlternate])
        UITestSupport.postMove(deltaX: 10, deltaY: 0, at: centre)
        UITestSupport.postModifier(0x3B, isDown: false, flags: .maskAlternate)
        UITestSupport.postModifier(0x3A, isDown: false, flags: [])

        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(holdsPointer, "a game's look-around with Ctrl and Alt down keeps the pointer")
        chooseMachineMenu("Release Pointer")
    }
}
