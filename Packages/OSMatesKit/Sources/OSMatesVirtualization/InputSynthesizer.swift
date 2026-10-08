import AppKit
import Carbon.HIToolbox
import IOKit.hidsystem
import OSMatesDomain

// Turns input actions into the AppKit events that `VZVirtualMachineView` turns into the reports of the guest's
// USB keyboard and pointing device (spike S1, ADR-0011).
//
// The events are what the view receives from real hardware: modifier changes carry the device-dependent flag of
// the key, as hardware events do, and mouse events carry their button number. Keys and buttons that go down stay
// down in `InputState` until they come up.
@MainActor
struct InputSynthesizer {
    // Scroll lines per wheel notch. The framework reports one line to a Linux guest as 10 units of
    // `REL_WHEEL_HI_RES`, and Linux counts 120 units as one notch.
    static let linesPerNotch = 12.0
    // Pointer positions between two points of a drag, so that the guest sees the pointer move while the button is
    // down.
    static let dragSteps = 8
    static let dragStepInterval = Duration.milliseconds(10)
    // The pause after each keystroke; see `letTheViewDeliver()`.
    static let keystrokeInterval = Duration.milliseconds(1)
    // The pause when input moves between the keyboard and the pointing device; see `handOver(to:)`.
    static let handoverInterval = Duration.milliseconds(50)

    let view: NSView
    let display: DisplaySpec
    let state: InputState

    func perform(_ action: InputAction) async throws {
        guard let window = view.window else { throw VirtualizationError.displayUnavailable }
        if let button = action.button, Self.buttonNumber(button) == nil {
            throw InputError.unsupportedButton(button)
        }
        switch action {
        case .press(let keystroke):
            await handOver(to: .keyboard)
            try press(keystroke, in: window)
            await Self.letTheViewDeliver()
        case .keyDown(let key):
            await handOver(to: .keyboard)
            try down(key, in: window)
            await Self.letTheViewDeliver()
        case .keyUp(let key):
            await handOver(to: .keyboard)
            try up(key, in: window)
            await Self.letTheViewDeliver()
        case .type(let text):
            let keystrokes = try USKeyboardLayout.keystrokes(typing: text)
            await handOver(to: .keyboard)
            for keystroke in keystrokes {
                try press(keystroke, in: window)
                await Self.letTheViewDeliver()
            }
        case .paste:
            throw VirtualizationError.inputFailed("pasting goes through the guest agent")
        case .move(let point):
            await handOver(to: .pointer)
            move(to: point, in: window)
        case .click(let point, let button, let count, let modifiers):
            try await holding(modifiers, in: window) {
                move(to: point, in: window)
                for click in 1...count {
                    send(mouse: Self.downType(button), button: button, at: point, clickCount: click, in: window)
                    send(mouse: Self.upType(button), button: button, at: point, clickCount: click, in: window)
                }
            }
        case .buttonDown(let button, let point):
            await handOver(to: .pointer)
            move(to: point, in: window)
            state.buttons.append(button)
            send(mouse: Self.downType(button), button: button, at: point, in: window)
        case .buttonUp(let button, let point):
            await handOver(to: .pointer)
            move(to: point, in: window)
            state.buttons.removeAll { $0 == button }
            send(mouse: Self.upType(button), button: button, at: point, in: window)
        case .drag(let path, let button, let modifiers):
            try await holding(modifiers, in: window) {
                move(to: path[0], in: window)
                state.buttons.append(button)
                send(mouse: Self.downType(button), button: button, at: path[0], in: window)
                // A drag that is cancelled part way lets the button up where the pointer is.
                defer {
                    state.buttons.removeAll { $0 == button }
                    send(mouse: Self.upType(button), button: button, at: state.pointer ?? path[0], in: window)
                }
                for (start, end) in zip(path, path.dropFirst()) {
                    for step in 1...Self.dragSteps {
                        try await Task.sleep(for: Self.dragStepInterval)
                        let fraction = Double(step) / Double(Self.dragSteps)
                        move(
                            to: DisplayPoint(
                                x: start.x + Int((Double(end.x - start.x) * fraction).rounded()),
                                y: start.y + Int((Double(end.y - start.y) * fraction).rounded())),
                            in: window)
                    }
                }
            }
        case .scroll(let point, let deltaX, let deltaY, let modifiers):
            try await holding(modifiers, in: window) {
                move(to: point, in: window)
                // A positive line scrolls up and to the right in the guest.
                guard
                    let scroll = CGEvent(
                        scrollWheelEvent2Source: nil,
                        units: .line,
                        wheelCount: 2,
                        wheel1: Int32((-deltaY * Self.linesPerNotch).rounded()),
                        wheel2: Int32((deltaX * Self.linesPerNotch).rounded()),
                        wheel3: 0
                    )
                else { throw VirtualizationError.inputFailed("cannot create a scroll event") }
                scroll.flags = CGEventFlags(rawValue: UInt64(state.flags.rawValue))
                guard let event = NSEvent(cgEvent: scroll) else {
                    throw VirtualizationError.inputFailed("cannot create a scroll event")
                }
                view.scrollWheel(with: event)
            }
        }
    }

    // MARK: - Keyboard

    // Lets the main run loop turn before the next keystroke. The view passes key events on to the guest's keyboard
    // later, from the run loop, and the guest receives only part of a burst sent in one turn: 41 to 61 of the 113
    // key presses of a 95-character string. `Task.yield()` is not enough; a 1 ms sleep delivers every keystroke,
    // in order, and types that string in 0.24 s.
    private static func letTheViewDeliver() async {
        try? await Task.sleep(for: keystrokeInterval)
    }

    // Modifiers already held stay held after the keystroke.
    private func press(_ keystroke: Keystroke, in window: NSWindow) throws {
        let added = KeyModifier.allCases.filter(keystroke.modifiers.contains).map(\.key).filter { modifier in
            !state.flags.contains(Self.flags(modifier))
        }
        for modifier in added {
            try down(modifier, in: window)
        }
        try down(keystroke.key, in: window)
        try up(keystroke.key, in: window)
        for modifier in added.reversed() {
            try up(modifier, in: window)
        }
    }

    private func holding(_ modifiers: Set<KeyModifier>, in window: NSWindow, _ body: () async throws -> Void)
        async throws
    {
        let added = KeyModifier.allCases.filter(modifiers.contains).map(\.key).filter { modifier in
            !state.flags.contains(Self.flags(modifier))
        }
        if !added.isEmpty {
            await handOver(to: .keyboard)
            for modifier in added {
                try down(modifier, in: window)
            }
        }
        await handOver(to: .pointer)
        do {
            try await body()
        } catch {
            if !added.isEmpty {
                await handOver(to: .keyboard)
                for modifier in added.reversed() {
                    try? up(modifier, in: window)
                }
            }
            throw error
        }
        if !added.isEmpty {
            await handOver(to: .keyboard)
            for modifier in added.reversed() {
                try up(modifier, in: window)
            }
        }
    }

    // The view passes keyboard and pointer events to two devices that reach the guest each on its own path, so an
    // event on one can overtake an earlier one on the other: with a 1 ms pause, a shift-click arrived as shift, shift
    // up, click. Unlike the engine's devices, the framework's tell nothing of what the guest has taken.
    private func handOver(to device: InputState.Device) async {
        defer { state.device = device }
        guard let last = state.device, last != device else { return }
        try? await Task.sleep(for: Self.handoverInterval)
    }

    private func down(_ key: Key, in window: NSWindow) throws {
        let code = try Self.keyCode(key)
        if key == .capsLock {
            // Each change of the Caps Lock flag is a press of the key.
            state.flags.formSymmetricDifference(.capsLock)
            send(key: .flagsChanged, code: code, flags: state.flags, in: window)
        } else if key.modifier != nil {
            state.flags.formUnion(Self.flags(key))
            send(key: .flagsChanged, code: code, flags: state.flags, in: window)
        } else {
            send(key: .keyDown, code: code, characters: Self.characters(key), flags: state.flags, in: window)
        }
    }

    private func up(_ key: Key, in window: NSWindow) throws {
        let code = try Self.keyCode(key)
        if key == .capsLock {
            return
        } else if key.modifier != nil {
            state.flags.subtract(Self.flags(key))
            send(key: .flagsChanged, code: code, flags: state.flags, in: window)
        } else {
            send(key: .keyUp, code: code, characters: Self.characters(key), flags: state.flags, in: window)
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

    // While a button is down the pointer drags.
    private func move(to point: DisplayPoint, in window: NSWindow) {
        state.pointer = point
        if let button = state.buttons.first {
            send(mouse: Self.draggedType(button), button: button, at: point, in: window)
        } else {
            send(mouse: .mouseMoved, button: .left, at: point, in: window)
        }
    }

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
                modifierFlags: state.flags,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: type == .mouseMoved ? 0 : clickCount,
                pressure: isPress ? 1 : 0
            ), let copy = base.cgEvent?.copy()
        else { return }
        // NSEvent.mouseEvent leaves the button number at 0; the view reads it to tell the buttons apart.
        copy.setIntegerValueField(.mouseEventButtonNumber, value: Int64(Self.buttonNumber(button) ?? 0))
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

    // The centre of a guest pixel in window coordinates. The view maps its bounds onto the whole display.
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
        case .middle, .back, .forward: .otherMouseDown
        }
    }

    private static func upType(_ button: MouseButton) -> NSEvent.EventType {
        switch button {
        case .left: .leftMouseUp
        case .right: .rightMouseUp
        case .middle, .back, .forward: .otherMouseUp
        }
    }

    private static func draggedType(_ button: MouseButton) -> NSEvent.EventType {
        switch button {
        case .left: .leftMouseDragged
        case .right: .rightMouseDragged
        case .middle, .back, .forward: .otherMouseDragged
        }
    }

    // The framework's pointing device has three buttons: buttons 3 and 4 reach a Linux guest as the middle one.
    private static func buttonNumber(_ button: MouseButton) -> Int? {
        switch button {
        case .left: 0
        case .right: 1
        case .middle: 2
        case .back, .forward: nil
        }
    }

    // The device-independent flag and the device-dependent one of the left or right key.
    private static func flags(_ key: Key) -> NSEvent.ModifierFlags {
        let (independent, dependent): (NSEvent.ModifierFlags, Int32) =
            switch key {
            case .shift: (.shift, NX_DEVICELSHIFTKEYMASK)
            case .rightShift: (.shift, NX_DEVICERSHIFTKEYMASK)
            case .control: (.control, NX_DEVICELCTLKEYMASK)
            case .rightControl: (.control, NX_DEVICERCTLKEYMASK)
            case .option: (.option, NX_DEVICELALTKEYMASK)
            case .rightOption: (.option, NX_DEVICERALTKEYMASK)
            case .command: (.command, NX_DEVICELCMDKEYMASK)
            case .rightCommand: (.command, NX_DEVICERCMDKEYMASK)
            default: ([], 0)
            }
        return independent.union(NSEvent.ModifierFlags(rawValue: UInt(dependent)))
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

    // Virtual key codes from Carbon's HIToolbox (Events.h). Apple's keyboards have no Print Screen, Scroll Lock,
    // Pause or F21 to F24, so neither has the framework's virtual keyboard.
    private static func keyCode(_ key: Key) throws -> Int {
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
        // The Help key sits where PC keyboards have Insert, and USB calls them one key.
        case .insert: kVK_Help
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
        case .f13: kVK_F13
        case .f14: kVK_F14
        case .f15: kVK_F15
        case .f16: kVK_F16
        case .f17: kVK_F17
        case .f18: kVK_F18
        case .f19: kVK_F19
        case .f20: kVK_F20
        case .shift: kVK_Shift
        case .control: kVK_Control
        case .option: kVK_Option
        case .command: kVK_Command
        case .rightShift: kVK_RightShift
        case .rightControl: kVK_RightControl
        case .rightOption: kVK_RightOption
        case .rightCommand: kVK_RightCommand
        case .capsLock: kVK_CapsLock
        case .numLock: kVK_ANSI_KeypadClear
        case .menu: kVK_ContextualMenu
        case .keypad0: kVK_ANSI_Keypad0
        case .keypad1: kVK_ANSI_Keypad1
        case .keypad2: kVK_ANSI_Keypad2
        case .keypad3: kVK_ANSI_Keypad3
        case .keypad4: kVK_ANSI_Keypad4
        case .keypad5: kVK_ANSI_Keypad5
        case .keypad6: kVK_ANSI_Keypad6
        case .keypad7: kVK_ANSI_Keypad7
        case .keypad8: kVK_ANSI_Keypad8
        case .keypad9: kVK_ANSI_Keypad9
        case .keypadDecimal: kVK_ANSI_KeypadDecimal
        case .keypadDivide: kVK_ANSI_KeypadDivide
        case .keypadMultiply: kVK_ANSI_KeypadMultiply
        case .keypadMinus: kVK_ANSI_KeypadMinus
        case .keypadPlus: kVK_ANSI_KeypadPlus
        case .keypadEnter: kVK_ANSI_KeypadEnter
        case .keypadEqual: kVK_ANSI_KeypadEquals
        case .printScreen, .scrollLock, .pause, .f21, .f22, .f23, .f24: throw InputError.unsupportedKey(key)
        }
    }
}

// The keys and buttons held down between actions, where the pointer is, and the device input last went to.
@MainActor
final class InputState {
    enum Device {
        case keyboard, pointer
    }

    var flags = NSEvent.ModifierFlags(rawValue: UInt(NX_NONCOALSESCEDMASK))
    var buttons: [MouseButton] = []
    var pointer: DisplayPoint?
    var device: Device?
}
