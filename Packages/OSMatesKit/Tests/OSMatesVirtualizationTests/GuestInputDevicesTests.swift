import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesScanout
import OSMatesTesting
import Testing
import Virtualization

@testable import OSMatesVirtualization

// An accelerated Linux run's input as the guest agent's keyboard and tablet take it: Linux codes at the keyboard's
// pace, the tablet's axis at the pixel, buttons apart, the wheel in high-resolution units, what is held let go, and
// a view's gate (ADR-0175).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct GuestInputDevicesTests {
    static let interval = Duration.milliseconds(4)
    let channel = FakeGuestInputChannel()
    let devices = GuestInputDevices(keyInterval: interval, handoverInterval: interval, dragStepInterval: .zero)

    init() {
        devices.attach(channel)
    }

    static func key(_ key: Key, _ isDown: Bool) -> [LinuxInputEvent] {
        [.key(LinuxKeyCodes.code(of: key), isDown: isDown)]
    }

    static func at(_ x: Int, _ y: Int, of width: Int = 1280, _ height: Int = 800) -> [LinuxInputEvent] {
        [
            .absolute(LinuxInputDevices.x, LinuxInputDevices.position(x, of: width)),
            .absolute(LinuxInputDevices.y, LinuxInputDevices.position(y, of: height)),
        ]
    }

    static func button(_ button: MouseButton, _ isDown: Bool, at x: Int, _ y: Int) -> [LinuxInputEvent] {
        at(x, y) + [.key(LinuxInputDevices.code(of: button), isDown: isDown)]
    }

    func gaps() -> [Duration] {
        let times = channel.sent.map(\.at)
        return zip(times, times.dropFirst()).map { $1 - $0 }
    }

    // As the framework's view keeps it: changes a millisecond apart at least, and turns a key interval apart.
    var keepsTheKeyboardPace: Bool {
        let times = channel.sent.map(\.at)
        return zip(times, times.dropFirst()).allSatisfy { $1 - $0 >= InputState.leastGap }
            && zip(times, times.dropFirst(2)).allSatisfy { $1 - $0 >= Self.interval }
    }

    @Test func aKeystrokesModifiersGoAroundItsKeyAtThePace() async throws {
        try await devices.perform(
            [.press(Keystroke(.a, modifiers: [.shift, .control]))], width: 1280, height: 800)
        #expect(
            channel.groups == [
                Self.key(.shift, true), Self.key(.control, true), Self.key(.a, true), Self.key(.a, false),
                Self.key(.control, false), Self.key(.shift, false),
            ])
        #expect(channel.sent.allSatisfy { $0.events.last == .report }, "each change ends with SYN_REPORT")
        #expect(keepsTheKeyboardPace, "\(gaps())")
        #expect(devices.keys.isEmpty)
    }

    @Test func textIsTypedAsUSKeystrokes() async throws {
        try await devices.perform([.type("aB")], width: 1280, height: 800)
        #expect(
            channel.groups == [
                Self.key(.a, true), Self.key(.a, false), Self.key(.shift, true), Self.key(.b, true),
                Self.key(.b, false), Self.key(.shift, false),
            ])
    }

    // A double click's presses and releases come at least 30 ms apart, which libinput's debouncing lets through.
    @Test func aClickMovesThenPressesAndReleasesItsButtonApart() async throws {
        try await devices.perform(
            [.click(at: DisplayPoint(x: 1279, y: 0), button: .left, count: 2, modifiers: [])], width: 1280,
            height: 800)
        #expect(
            channel.groups == [
                Self.at(1279, 0), Self.button(.left, true, at: 1279, 0), Self.button(.left, false, at: 1279, 0),
                Self.button(.left, true, at: 1279, 0), Self.button(.left, false, at: 1279, 0),
            ])
        #expect(gaps().dropFirst().allSatisfy { $0 >= GuestInputDevices.buttonGap }, "\(gaps())")
        #expect(devices.pointer == DisplayPoint(x: 1279, y: 0))
    }

    @Test func aShiftClickWaitsForTheHandoverBothWays() async throws {
        try await devices.perform(
            [.click(at: DisplayPoint(x: 640, y: 400), button: .right, count: 1, modifiers: [.shift])], width: 1280,
            height: 800)
        #expect(
            channel.groups == [
                Self.key(.shift, true), Self.at(640, 400), Self.button(.right, true, at: 640, 400),
                Self.button(.right, false, at: 640, 400), Self.key(.shift, false),
            ])
        let gaps = gaps()
        #expect(gaps.first! >= Self.interval && gaps.last! >= Self.interval, "\(gaps)")
    }

    @Test func aDragMovesThroughItsPathWithItsButtonDown() async throws {
        try await devices.perform(
            [.drag(path: [DisplayPoint(x: 0, y: 0), DisplayPoint(x: 80, y: 40)], button: .left, modifiers: [])],
            width: 1280, height: 800)
        let groups = channel.groups
        try #require(groups.count == 1 + 1 + InputSynthesizer.dragSteps + 1)
        #expect(groups[0] == Self.at(0, 0) && groups[1] == Self.button(.left, true, at: 0, 0))
        #expect(groups[2] == Self.at(10, 5) && groups[groups.count - 2] == Self.at(80, 40))
        #expect(groups.last == Self.button(.left, false, at: 80, 40))
        #expect(devices.buttons.isEmpty)
    }

    // Linux's HID input: REL_WHEEL_HI_RES at 120 a notch, REL_WHEEL each time those make a whole notch, which the
    // part of one carries to the next scroll; a positive notch scrolls down and right.
    @Test func aScrollIsHighResolutionUnitsAndWholeNotches() async throws {
        let point = DisplayPoint(x: 10, y: 10)
        try await devices.perform(
            [.scroll(at: point, deltaX: 0, deltaY: 1.5, modifiers: [])], width: 1280, height: 800)
        try await devices.perform(
            [.scroll(at: point, deltaX: 0.25, deltaY: 0.5, modifiers: [])], width: 1280, height: 800)
        #expect(
            channel.groups == [
                Self.at(10, 10),
                [.relative(LinuxInputDevices.wheel, -1), .relative(LinuxInputDevices.wheelHighResolution, -180)],
                Self.at(10, 10),
                [
                    .relative(LinuxInputDevices.wheel, -1), .relative(LinuxInputDevices.wheelHighResolution, -60),
                    .relative(LinuxInputDevices.horizontalWheelHighResolution, 30),
                ],
            ])
    }

    @Test func aLongScrollGoesInEventsOfTenNotchesApart() async throws {
        try await devices.perform(
            [.scroll(at: DisplayPoint(x: 0, y: 0), deltaX: 0, deltaY: -25, modifiers: [])], width: 1280,
            height: 800)
        let wheels = channel.groups.dropFirst()
        #expect(wheels.count == 3)
        let units = wheels.compactMap { $0.first { $0.code == LinuxInputDevices.wheelHighResolution }?.value }
        #expect(units.reduce(0, +) == 25 * 120 && units.allSatisfy { $0 <= 10 * 120 }, "\(units)")
        #expect(gaps().dropFirst().allSatisfy { $0 >= GuestInputDevices.wheelGap }, "\(gaps())")
    }

    @Test func whatIsHeldStaysDownUntilReleased() async throws {
        try await devices.perform(
            [.keyDown(.control), .keyDown(.c), .buttonDown(.middle, at: DisplayPoint(x: 5, y: 5))], width: 1280,
            height: 800)
        #expect(devices.keys == [.control, .c] && devices.buttons == [.middle])
        channel.forget()
        await devices.releaseHeld()
        #expect(
            channel.groups == [
                Self.key(.c, false), Self.key(.control, false),
                [.key(LinuxInputDevices.code(of: .middle), isDown: false)],
            ])
        #expect(devices.keys.isEmpty && devices.buttons.isEmpty)
    }

    // ADR-0174: a closed view sends no press, move or scroll; a release still goes.
    @Test func aClosedGateSendsNoPressAndAReleaseStillGoes() async throws {
        try await devices.perform([.keyDown(.a)], width: 1280, height: 800)
        channel.forget()
        let gate = ViewInputGate()
        gate.close()
        let deadline = gate.deadline(after: 0)
        for action in [
            InputAction.keyDown(.b), .move(to: DisplayPoint(x: 1, y: 1)),
            .buttonDown(.left, at: DisplayPoint(x: 1, y: 1)),
            .scroll(at: DisplayPoint(x: 1, y: 1), deltaX: 0, deltaY: 1, modifiers: []),
        ] {
            await #expect(throws: InputError.inputExpired) {
                try await devices.perform([action], width: 1280, height: 800, deadline: deadline)
            }
        }
        #expect(channel.sent.isEmpty)
        try await devices.perform([.keyUp(.a)], width: 1280, height: 800, deadline: deadline)
        #expect(channel.groups == [Self.key(.a, false)])
    }

    @Test func aPointOffTheDisplayIsRefusedBeforeAnythingGoes() async {
        await #expect(throws: InputError.pointOutsideDisplay(DisplayPoint(x: 1280, y: 0), width: 1280, height: 800)) {
            try await devices.perform(
                [.press(Keystroke(.a)), .move(to: DisplayPoint(x: 1280, y: 0))], width: 1280, height: 800)
        }
        #expect(channel.sent.isEmpty)
    }

    @Test func withoutTheAgentsConnectionInputFails() async {
        let unconnected = GuestInputDevices()
        await #expect(throws: VirtualizationError.self) {
            try await unconnected.perform([.press(Keystroke(.a))], width: 1280, height: 800)
        }
        devices.detach(channel)
        #expect(!devices.isConnected)
    }

    // The agent let go of what the last connection pressed, so a new one starts with nothing down.
    @Test func aNewConnectionStartsWithNothingDown() async throws {
        try await devices.perform(
            [.keyDown(.shift), .buttonDown(.left, at: DisplayPoint(x: 3, y: 3))], width: 1280, height: 800)
        let next = FakeGuestInputChannel()
        devices.detach(channel)
        devices.attach(next)
        #expect(devices.keys.isEmpty && devices.buttons.isEmpty && devices.pointer == nil)
        try await devices.perform([.press(Keystroke(.a))], width: 1280, height: 800)
        #expect(next.groups == [Self.key(.a, true), Self.key(.a, false)])
    }

    @Test func aConnectionThatClosedTakesNothingAndTheInputGoesOn() async throws {
        channel.close()
        try await devices.perform([.press(Keystroke(.a))], width: 1280, height: 800)
        #expect(channel.sent.isEmpty)
    }

    @Test func pastingGoesThroughTheAgentsClipboard() async {
        await #expect(throws: VirtualizationError.self) {
            try await devices.perform([.paste("x")], width: 1280, height: 800)
        }
        #expect(channel.sent.isEmpty)
    }

    // Two displays in a row, the second at its screen's scale on a desktop in logical pixels (ADR-0226).
    static let row = DesktopLayout(
        desktop: "gnome", units: .logical,
        displays: [
            DesktopLayout.Display(display: 0, connector: "Virtual-1", x: 0, y: 0, width: 1280, height: 800, scale: 1),
            DesktopLayout.Display(display: 1, connector: "Virtual-2", x: 1280, y: 0, width: 960, height: 600, scale: 2),
        ])
    static let sizes: [Int: (width: Int, height: Int)] = [0: (1280, 800), 1: (1920, 1200)]

    static func at(_ point: DisplayPoint, _ map: TabletMap) -> [LinuxInputEvent] {
        let place = map.tablet(point)
        return [.absolute(LinuxInputDevices.x, Int32(place.x)), .absolute(LinuxInputDevices.y, Int32(place.y))]
    }

    // Each display's pixel lands on the one tablet through the agent's layout, which the desktop spreads over the
    // bounding box of its outputs, as the engine's USB tablet does.
    @Test func aLaterDisplaysPointLandsThroughTheLayout() async throws {
        let map = TabletMap(sizes: Self.sizes, layout: Self.row, takesEveryDisplay: true)
        let point = DisplayPoint(x: 959, y: 599, display: 1)
        try await devices.perform([.click(at: point, button: .left, count: 1, modifiers: [])], map: map)
        let place = map.tablet(point)
        #expect(Int(place.x) == Int(((1280 + 959.5 / 2) / 2240 * 32767).rounded()))
        #expect(Int(place.y) == Int((599.5 / 2 / 800 * 32767).rounded()))
        #expect(
            channel.groups == [
                Self.at(point, map), Self.at(point, map) + [.key(LinuxInputDevices.code(of: .left), isDown: true)],
                Self.at(point, map) + [.key(LinuxInputDevices.code(of: .left), isDown: false)],
            ])
        #expect(devices.pointer == point)
    }

    // Before the agent reports the layout, display 0 alone takes the pointer, as on the engine.
    @Test func aLaterDisplayWaitsForTheLayout() async {
        let guessed = TabletMap(sizes: Self.sizes, layout: nil, takesEveryDisplay: false)
        await #expect(throws: InputError.displayLayoutUnknown(1)) {
            try await devices.perform([.move(to: DisplayPoint(x: 0, y: 0, display: 1))], map: guessed)
        }
        await #expect(throws: InputError.displayNotShown(2)) {
            try await devices.perform(
                [.move(to: DisplayPoint(x: 0, y: 0, display: 2))],
                map: TabletMap(sizes: Self.sizes, layout: Self.row, takesEveryDisplay: true))
        }
        #expect(channel.sent.isEmpty)
    }

    // A drag from one display to another crosses the desktop between them on the tablet, and ends on the second.
    @Test func aDragCrossesFromOneDisplayToAnother() async throws {
        let map = TabletMap(sizes: Self.sizes, layout: Self.row, takesEveryDisplay: true)
        let (start, end) = (DisplayPoint(x: 640, y: 400), DisplayPoint(x: 960, y: 600, display: 1))
        try await devices.perform([.drag(path: [start, end], button: .left, modifiers: [])], map: map)
        let groups = channel.groups
        try #require(groups.count == 1 + 1 + InputSynthesizer.dragSteps + 1)
        let places = groups.dropFirst(2).dropLast().map { group in
            group.first { $0.type == LinuxInputEvent.absoluteType && $0.code == LinuxInputDevices.x }?.value ?? -1
        }
        #expect(places == places.sorted() && places.last == Int32(map.tablet(end).x), "\(places)")
        #expect(groups.last == Self.at(end, map) + [.key(LinuxInputDevices.code(of: .left), isDown: false)])
        #expect(devices.pointer == end)
    }
}

// The person's pointer over the accelerated display, as the window's input, and where input goes with 3D on and off.
@MainActor
@Suite struct AcceleratedInputViewTests {
    final class Inputs: @unchecked Sendable {
        var received: [WindowInput] = []
    }

    @Test func aPointOfTheViewIsTheGuestPixelUnderIt() {
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 400)
        let pixel = { (x: Double, y: Double) in
            AcceleratedInputView.pixel(at: CGPoint(x: x, y: y), in: bounds, flipped: false, width: 1280, height: 800)
        }
        #expect(pixel(0, 399.9) == DisplayPoint(x: 0, y: 0))
        #expect(pixel(639.9, 0.1) == DisplayPoint(x: 1279, y: 799))
        #expect(pixel(320, 200) == DisplayPoint(x: 640, y: 400))
        #expect(pixel(640, 200) == nil && pixel(-1, 200) == nil && pixel(10, 400.5) == nil)
        let nearest = AcceleratedInputView.nearestPixel(
            at: CGPoint(x: 700, y: -20), in: bounds, flipped: false, width: 1280, height: 800)
        #expect(nearest == DisplayPoint(x: 1279, y: 799), "off the view, at the display's edge")
        let flipped = AcceleratedInputView.pixel(
            at: CGPoint(x: 0, y: 0.1), in: bounds, flipped: true, width: 1280, height: 800)
        #expect(flipped == DisplayPoint(x: 0, y: 0))
    }

    @Test func theViewSendsThePersonsPressMoveAndReleaseAtTheirPixels() throws {
        let inputs = Inputs()
        let view = AcceleratedInputView(shown: DisplaySpec(width: 1280, height: 800)) { inputs.received.append($0) }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled], backing: .buffered,
            defer: false)
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        window.contentView?.addSubview(view)
        func event(_ type: NSEvent.EventType, _ x: Double, _ y: Double) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.mouseMoved(with: try event(.mouseMoved, 320, 200))
        view.mouseDown(with: try event(.leftMouseDown, 320, 200))
        view.mouseDragged(with: try event(.leftMouseDragged, 700, 200))
        view.mouseUp(with: try event(.leftMouseUp, 700, 200))
        view.mouseUp(with: try event(.leftMouseUp, 10, 10))
        #expect(
            inputs.received == [
                .action(.move(to: DisplayPoint(x: 640, y: 400))),
                .action(.buttonDown(.left, at: DisplayPoint(x: 640, y: 400))),
                .action(.move(to: DisplayPoint(x: 1279, y: 400))),
                .action(.buttonUp(.left, at: DisplayPoint(x: 1279, y: 400))),
            ], "a release without its press sends nothing")

        // After a resize the same corners are the new size's.
        view.shown = DisplaySpec(width: 1600, height: 900)
        view.mouseDown(with: try event(.leftMouseDown, 0, 0.1))
        #expect(inputs.received.last == .action(.buttonDown(.left, at: DisplayPoint(x: 0, y: 899))))
        view.rightMouseDown(with: try event(.rightMouseDown, 639.9, 399.9))
        #expect(inputs.received.last == .action(.buttonDown(.right, at: DisplayPoint(x: 1599, y: 0))))
    }

    @Test func theViewTakesTheFocusAndHidesTheMacsPointerUnlessAnAgentDrives() {
        let view = AcceleratedInputView(shown: DisplaySpec(width: 1280, height: 800)) { _ in }
        #expect(view.acceptsFirstResponder)
        #expect(!view.showsMacPointer)
        view.showsMacPointer = true
        #expect(view.showsMacPointer)
    }

    // A later display's view takes the person's pointer once the guest does through it, its points on its display;
    // before, it sends nothing and says why through its hooks. A drag that leaves it goes on in the sibling window
    // under it (ADR-0226).
    @Test func aLaterDisplaysViewTakesThePointerOnceTheGuestDoes() throws {
        final class Refusals {
            var seen: [DisplayPointerAccess] = []
        }
        let inputs = Inputs()
        let refusals = Refusals()
        let view = AcceleratedInputView(index: 2, shown: DisplaySpec(width: 1280, height: 800)) {
            inputs.received.append($0)
        }
        view.hooks.pointerRefused = { refusals.seen.append($0) }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled], backing: .buffered,
            defer: false)
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        window.contentView?.addSubview(view)
        func event(_ type: NSEvent.EventType, _ x: Double, _ y: Double) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        #expect(!view.takesPointer && view.access == .everyDisplayWaitsForAgent)
        view.mouseMoved(with: try event(.mouseMoved, 320, 200))
        view.setPointerAccess(.waitsForAgent)
        view.mouseDown(with: try event(.leftMouseDown, 320, 200))
        #expect(inputs.received.isEmpty && refusals.seen == [.everyDisplayWaitsForAgent, .waitsForAgent])

        view.setPointerAccess(.takes)
        view.hooks.siblingPoint = { _ in DisplayPoint(x: 5, y: 6, display: 1) }
        view.mouseMoved(with: try event(.mouseMoved, 320, 200))
        view.mouseDown(with: try event(.leftMouseDown, 320, 200))
        view.mouseDragged(with: try event(.leftMouseDragged, 700, 200))
        view.mouseUp(with: try event(.leftMouseUp, 700, 200))
        #expect(
            inputs.received == [
                .action(.move(to: DisplayPoint(x: 640, y: 400, display: 2))),
                .action(.buttonDown(.left, at: DisplayPoint(x: 640, y: 400, display: 2))),
                .action(.move(to: DisplayPoint(x: 5, y: 6, display: 1))),
                .action(.buttonUp(.left, at: DisplayPoint(x: 5, y: 6, display: 1))),
            ])
        view.setPointerAccess(.desktopUnreadable)
        view.scrollWheel(with: try event(.mouseMoved, 320, 200))
        #expect(refusals.seen.last == .desktopUnreadable && inputs.received.count == 4)
    }

    // The first click from another of the machine's windows reaches the guest; the hooks decide.
    @Test func theFirstClickFollowsTheMachinesOtherWindows() {
        let view = AcceleratedInputView(index: 1, shown: DisplaySpec(width: 1280, height: 800)) { _ in }
        #expect(!view.acceptsFirstMouse(for: nil))
        view.hooks.takesFirstClick = { true }
        #expect(view.acceptsFirstMouse(for: nil))
    }

    // 3D on: the guest agent's devices; 3D off: the framework's view; no display, no input.
    @Test func inputGoesWhereTheRunsGPULeavesIt() {
        let display = DisplaySpec(width: 1280, height: 800)
        #expect(InputPath(display: display, accelerated: true) == .guestAgent)
        #expect(InputPath(display: display, accelerated: false) == .frameworkView)
        #expect(InputPath(display: nil, accelerated: false) == .none)
        #expect(InputPath(display: nil, accelerated: true) == .none)
    }
}
