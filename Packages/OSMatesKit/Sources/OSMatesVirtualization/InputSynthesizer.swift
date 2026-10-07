import AppKit
import Carbon.HIToolbox
import IOKit.hidsystem
import OSMatesDomain

/// Turns input actions into the AppKit events that `VZVirtualMachineView` turns into the reports of the guest's
/// USB keyboard and pointing device (spike S1, ADR-0011).
///
/// The events are what the view receives from real hardware: modifier changes carry the device-dependent flag of
/// the left-hand key, as hardware events do, and mouse events carry their button number.
@MainActor
struct InputSynthesizer {
    /// Scroll lines per wheel notch. The framework reports one line to a Linux guest as 10 units of
    /// `REL_WHEEL_HI_RES`, and Linux counts 120 units as one notch.
    static let linesPerNotch = 12
    /// Pointer positions between the two ends of a drag, so that the guest sees the pointer move while the button
    /// is down.
    static let dragSteps = 8
    static let dragStepInterval = Duration.milliseconds(10)
    /// The pause after each keystroke; see `letTheViewDeliver()`.
    static let keystrokeInterval = Duration.milliseconds(1)

    let view: NSView
    let display: DisplaySpec

    func perform(_ action: InputAction) async throws {
        guard let window = view.window else { throw VirtualizationError.displayUnavailable }
        switch action {
        case .press(let keystroke):
            press(keystroke, in: window)
            await Self.letTheViewDeliver()
        case .type(let text):
            for keystroke in try USKeyboardLayout.keystrokes(typing: text) {
                press(keystroke, in: window)
                await Self.letTheViewDeliver()
            }
        case .move(let point):
            send(mouse: .mouseMoved, button: .left, at: point, in: window)
        case .click(let point, let button, let count):
            send(mouse: .mouseMoved, button: .left, at: point, in: window)
            for click in 1...count {
                send(mouse: Self.downType(button), button: button, at: point, clickCount: click, in: window)
                send(mouse: Self.upType(button), button: button, at: point, clickCount: click, in: window)
            }
        case .drag(let start, let end, let button):
            send(mouse: .mouseMoved, button: .left, at: start, in: window)
            send(mouse: Self.downType(button), button: button, at: start, in: window)
            for step in 1...Self.dragSteps {
                try await Task.sleep(for: Self.dragStepInterval)
                let fraction = Double(step) / Double(Self.dragSteps)
                let point = DisplayPoint(
                    x: start.x + Int((Double(end.x - start.x) * fraction).rounded()),
                    y: start.y + Int((Double(end.y - start.y) * fraction).rounded())
                )
                send(mouse: Self.draggedType(button), button: button, at: point, in: window)
            }
            send(mouse: Self.upType(button), button: button, at: end, in: window)
        case .scroll(let point, let deltaX, let deltaY):
            send(mouse: .mouseMoved, button: .left, at: point, in: window)
            // A positive line scrolls up and to the right in the guest.
            guard
                let scroll = CGEvent(
                    scrollWheelEvent2Source: nil,
                    units: .line,
                    wheelCount: 2,
                    wheel1: Int32(-deltaY * Self.linesPerNotch),
                    wheel2: Int32(deltaX * Self.linesPerNotch),
                    wheel3: 0
                ), let event = NSEvent(cgEvent: scroll)
            else { throw VirtualizationError.inputFailed("cannot create a scroll event") }
            view.scrollWheel(with: event)
        }
    }

    // MARK: - Keyboard

    /// Lets the main run loop turn before the next keystroke. The view passes key events on to the guest's keyboard
    /// later, from the run loop, and the guest receives only part of a burst sent in one turn: 41 to 61 of the 113
    /// key presses of a 95-character string. `Task.yield()` is not enough; a 1 ms sleep delivers every keystroke,
    /// in order, and types that string in 0.24 s.
    private static func letTheViewDeliver() async {
        try? await Task.sleep(for: keystrokeInterval)
    }

    private func press(_ keystroke: Keystroke, in window: NSWindow) {
        let modifiers = KeyModifier.allCases.filter(keystroke.modifiers.contains)
        var flags = NSEvent.ModifierFlags(rawValue: UInt(NX_NONCOALSESCEDMASK))
        for modifier in modifiers {
            flags.formUnion(Self.flags(modifier))
            send(key: .flagsChanged, code: Self.keyCode(modifier), flags: flags, in: window)
        }
        send(
            key: .keyDown, code: Self.keyCode(keystroke.key), characters: Self.characters(keystroke.key), flags: flags,
            in: window)
        send(
            key: .keyUp, code: Self.keyCode(keystroke.key), characters: Self.characters(keystroke.key), flags: flags,
            in: window)
        for modifier in modifiers.reversed() {
            flags.subtract(Self.flags(modifier))
            send(key: .flagsChanged, code: Self.keyCode(modifier), flags: flags, in: window)
        }
    }

    private func send(
        key type: NSEvent.EventType,
        code: Int,
        characters: String = "",
        flags: NSEvent.ModifierFlags,
        in window: NSWindow
    ) {
        guard
            let event = NSEvent.keyEvent(
                with: type,
                location: .zero,
                modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: UInt16(code)
            )
        else { return }
        switch type {
        case .keyDown: view.keyDown(with: event)
        case .keyUp: view.keyUp(with: event)
        default: view.flagsChanged(with: event)
        }
    }

    // MARK: - Pointer

    private func send(
        mouse type: NSEvent.EventType,
        button: MouseButton,
        at point: DisplayPoint,
        clickCount: Int = 1,
        in window: NSWindow
    ) {
        let isPress = [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type)
        guard
            let base = NSEvent.mouseEvent(
                with: type,
                location: windowLocation(of: point),
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: type == .mouseMoved ? 0 : clickCount,
                pressure: isPress ? 1 : 0
            ), let copy = base.cgEvent?.copy()
        else { return }
        // NSEvent.mouseEvent leaves the button number at 0; the view reads it to tell the buttons apart.
        copy.setIntegerValueField(.mouseEventButtonNumber, value: Int64(Self.buttonNumber(button)))
        guard let event = NSEvent(cgEvent: copy) else { return }
        switch type {
        case .mouseMoved: view.mouseMoved(with: event)
        case .leftMouseDown: view.mouseDown(with: event)
        case .leftMouseUp: view.mouseUp(with: event)
        case .leftMouseDragged: view.mouseDragged(with: event)
        case .rightMouseDown: view.rightMouseDown(with: event)
        case .rightMouseUp: view.rightMouseUp(with: event)
        case .rightMouseDragged: view.rightMouseDragged(with: event)
        case .otherMouseDown: view.otherMouseDown(with: event)
        case .otherMouseUp: view.otherMouseUp(with: event)
        default: view.otherMouseDragged(with: event)
        }
    }

    /// The centre of a guest pixel in window coordinates. The view maps its bounds onto the whole display.
    private func windowLocation(of point: DisplayPoint) -> NSPoint {
        let bounds = view.bounds
        let x = (Double(point.x) + 0.5) / Double(display.width) * bounds.width
        let fromTop = (Double(point.y) + 0.5) / Double(display.height) * bounds.height
        return view.convert(NSPoint(x: x, y: view.isFlipped ? fromTop : bounds.height - fromTop), to: nil)
    }

    // MARK: - Tables

    private static func downType(_ button: MouseButton) -> NSEvent.EventType {
        switch button {
        case .left: .leftMouseDown
        case .right: .rightMouseDown
        case .middle: .otherMouseDown
        }
    }

    private static func upType(_ button: MouseButton) -> NSEvent.EventType {
        switch button {
        case .left: .leftMouseUp
        case .right: .rightMouseUp
        case .middle: .otherMouseUp
        }
    }

    private static func draggedType(_ button: MouseButton) -> NSEvent.EventType {
        switch button {
        case .left: .leftMouseDragged
        case .right: .rightMouseDragged
        case .middle: .otherMouseDragged
        }
    }

    private static func buttonNumber(_ button: MouseButton) -> Int {
        switch button {
        case .left: 0
        case .right: 1
        case .middle: 2
        }
    }

    private static func flags(_ modifier: KeyModifier) -> NSEvent.ModifierFlags {
        switch modifier {
        case .shift: NSEvent.ModifierFlags.shift.union(.init(rawValue: UInt(NX_DEVICELSHIFTKEYMASK)))
        case .control: NSEvent.ModifierFlags.control.union(.init(rawValue: UInt(NX_DEVICELCTLKEYMASK)))
        case .option: NSEvent.ModifierFlags.option.union(.init(rawValue: UInt(NX_DEVICELALTKEYMASK)))
        case .command: NSEvent.ModifierFlags.command.union(.init(rawValue: UInt(NX_DEVICELCMDKEYMASK)))
        }
    }

    private static func keyCode(_ modifier: KeyModifier) -> Int {
        switch modifier {
        case .shift: kVK_Shift
        case .control: kVK_Control
        case .option: kVK_Option
        case .command: kVK_Command
        }
    }

    private static func characters(_ key: Key) -> String {
        switch key {
        case .return: "\r"
        case .tab: "\t"
        case .space: " "
        case .delete: "\u{7F}"
        case .escape: "\u{1B}"
        default: key.rawValue.count == 1 ? key.rawValue : ""
        }
    }

    /// Virtual key codes from Carbon's HIToolbox (Events.h).
    private static func keyCode(_ key: Key) -> Int {
        switch key {
        case .a: kVK_ANSI_A
        case .b: kVK_ANSI_B
        case .c: kVK_ANSI_C
        case .d: kVK_ANSI_D
        case .e: kVK_ANSI_E
        case .f: kVK_ANSI_F
        case .g: kVK_ANSI_G
        case .h: kVK_ANSI_H
        case .i: kVK_ANSI_I
        case .j: kVK_ANSI_J
        case .k: kVK_ANSI_K
        case .l: kVK_ANSI_L
        case .m: kVK_ANSI_M
        case .n: kVK_ANSI_N
        case .o: kVK_ANSI_O
        case .p: kVK_ANSI_P
        case .q: kVK_ANSI_Q
        case .r: kVK_ANSI_R
        case .s: kVK_ANSI_S
        case .t: kVK_ANSI_T
        case .u: kVK_ANSI_U
        case .v: kVK_ANSI_V
        case .w: kVK_ANSI_W
        case .x: kVK_ANSI_X
        case .y: kVK_ANSI_Y
        case .z: kVK_ANSI_Z
        case .digit0: kVK_ANSI_0
        case .digit1: kVK_ANSI_1
        case .digit2: kVK_ANSI_2
        case .digit3: kVK_ANSI_3
        case .digit4: kVK_ANSI_4
        case .digit5: kVK_ANSI_5
        case .digit6: kVK_ANSI_6
        case .digit7: kVK_ANSI_7
        case .digit8: kVK_ANSI_8
        case .digit9: kVK_ANSI_9
        case .minus: kVK_ANSI_Minus
        case .equal: kVK_ANSI_Equal
        case .leftBracket: kVK_ANSI_LeftBracket
        case .rightBracket: kVK_ANSI_RightBracket
        case .backslash: kVK_ANSI_Backslash
        case .semicolon: kVK_ANSI_Semicolon
        case .quote: kVK_ANSI_Quote
        case .grave: kVK_ANSI_Grave
        case .comma: kVK_ANSI_Comma
        case .period: kVK_ANSI_Period
        case .slash: kVK_ANSI_Slash
        case .return: kVK_Return
        case .tab: kVK_Tab
        case .space: kVK_Space
        case .delete: kVK_Delete
        case .forwardDelete: kVK_ForwardDelete
        case .escape: kVK_Escape
        case .left: kVK_LeftArrow
        case .right: kVK_RightArrow
        case .up: kVK_UpArrow
        case .down: kVK_DownArrow
        case .home: kVK_Home
        case .end: kVK_End
        case .pageUp: kVK_PageUp
        case .pageDown: kVK_PageDown
        case .f1: kVK_F1
        case .f2: kVK_F2
        case .f3: kVK_F3
        case .f4: kVK_F4
        case .f5: kVK_F5
        case .f6: kVK_F6
        case .f7: kVK_F7
        case .f8: kVK_F8
        case .f9: kVK_F9
        case .f10: kVK_F10
        case .f11: kVK_F11
        case .f12: kVK_F12
        }
    }
}
