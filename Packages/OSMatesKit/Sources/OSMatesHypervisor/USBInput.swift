import Foundation
import OSMatesDomain

// The machine's USB keyboard and tablet, and the reports that input actions become.
final class USBInput: Sendable {
    let keyboard = USBHIDDevice(.keyboard)
    let tablet = USBHIDDevice(.tablet)
    // Positions between the two ends of a drag, so that the guest sees the pointer move while the button is down.
    static let dragSteps = 8

    // `width` and `height` are the display's current size, which points are in.
    func perform(_ action: InputAction, width: Int, height: Int) throws {
        for point in action.points {
            guard point.x >= 0, point.y >= 0, point.x < width, point.y < height else {
                throw InputError.pointOutsideDisplay(point, width: width, height: height)
            }
        }
        func at(_ point: DisplayPoint, buttons: UInt8 = 0, wheel: Int8 = 0, pan: Int8 = 0) {
            tablet.send(
                Self.tabletReport(point, width: width, height: height, buttons: buttons, wheel: wheel, pan: pan))
        }
        switch action {
        case .press(let keystroke):
            press(keystroke)
        case .type(let text):
            for keystroke in try USKeyboardLayout.keystrokes(typing: text) {
                press(keystroke)
            }
        case .move(let point):
            at(point)
        case .click(let point, let button, let count):
            at(point)
            for _ in 0..<count {
                at(point, buttons: Self.bit(button))
                at(point)
            }
        case .drag(let start, let end, let button):
            at(start)
            at(start, buttons: Self.bit(button))
            for step in 1...Self.dragSteps {
                let fraction = Double(step) / Double(Self.dragSteps)
                let point = DisplayPoint(
                    x: start.x + Int((Double(end.x - start.x) * fraction).rounded()),
                    y: start.y + Int((Double(end.y - start.y) * fraction).rounded()))
                at(point, buttons: Self.bit(button))
            }
            at(end)
        case .scroll(let point, let deltaX, let deltaY):
            at(point)
            // A positive wheel value scrolls up, a positive pan value right; a report holds at most 127 notches.
            var wheel = -deltaY
            var pan = deltaX
            while wheel != 0 || pan != 0 {
                let notches = (Int8(clamping: wheel), Int8(clamping: pan))
                at(point, wheel: notches.0, pan: notches.1)
                wheel -= Int(notches.0)
                pan -= Int(notches.1)
            }
        }
    }

    private func press(_ keystroke: Keystroke) {
        var modifiers: UInt8 = 0
        for modifier in KeyModifier.allCases where keystroke.modifiers.contains(modifier) {
            modifiers |= Self.bit(modifier)
            keyboard.send(Self.keyboardReport(modifiers: modifiers))
        }
        keyboard.send(Self.keyboardReport(modifiers: modifiers, key: Self.usage(keystroke.key)))
        keyboard.send(Self.keyboardReport(modifiers: modifiers))
        for modifier in KeyModifier.allCases.reversed() where keystroke.modifiers.contains(modifier) {
            modifiers &= ~Self.bit(modifier)
            keyboard.send(Self.keyboardReport(modifiers: modifiers))
        }
    }

    // MARK: - Reports

    // The boot keyboard report (HID 1.11, appendix B.1): modifiers, a reserved byte and up to six keys.
    static func keyboardReport(modifiers: UInt8, key: UInt8? = nil) -> Data {
        Data([modifiers, 0, key ?? 0, 0, 0, 0, 0, 0])
    }

    // Buttons, absolute X and Y from 0 to 32767 at the centre of the pixel, the wheel and the horizontal pan.
    static func tabletReport(
        _ point: DisplayPoint, width: Int, height: Int, buttons: UInt8, wheel: Int8 = 0, pan: Int8 = 0
    ) -> Data {
        let x = UInt16(((Double(point.x) + 0.5) / Double(width) * 32767).rounded())
        let y = UInt16(((Double(point.y) + 0.5) / Double(height) * 32767).rounded())
        return Data([buttons, UInt8(x & 0xFF), UInt8(x >> 8), UInt8(y & 0xFF), UInt8(y >> 8)])
            + Data([UInt8(bitPattern: wheel), UInt8(bitPattern: pan)])
    }

    private static func bit(_ button: MouseButton) -> UInt8 {
        switch button {
        case .left: 1
        case .right: 2
        case .middle: 4
        }
    }

    // The left-hand modifier keys; Command is the GUI key, which Windows calls the Windows key.
    private static func bit(_ modifier: KeyModifier) -> UInt8 {
        switch modifier {
        case .control: 0x01
        case .shift: 0x02
        case .option: 0x04
        case .command: 0x08
        }
    }

    // Usages on the Keyboard/Keypad page (HID Usage Tables 1.5, chapter 10).
    static func usage(_ key: Key) -> UInt8 {
        switch key {
        case .a: 0x04
        case .b: 0x05
        case .c: 0x06
        case .d: 0x07
        case .e: 0x08
        case .f: 0x09
        case .g: 0x0A
        case .h: 0x0B
        case .i: 0x0C
        case .j: 0x0D
        case .k: 0x0E
        case .l: 0x0F
        case .m: 0x10
        case .n: 0x11
        case .o: 0x12
        case .p: 0x13
        case .q: 0x14
        case .r: 0x15
        case .s: 0x16
        case .t: 0x17
        case .u: 0x18
        case .v: 0x19
        case .w: 0x1A
        case .x: 0x1B
        case .y: 0x1C
        case .z: 0x1D
        case .digit1: 0x1E
        case .digit2: 0x1F
        case .digit3: 0x20
        case .digit4: 0x21
        case .digit5: 0x22
        case .digit6: 0x23
        case .digit7: 0x24
        case .digit8: 0x25
        case .digit9: 0x26
        case .digit0: 0x27
        case .return: 0x28
        case .escape: 0x29
        case .delete: 0x2A
        case .tab: 0x2B
        case .space: 0x2C
        case .minus: 0x2D
        case .equal: 0x2E
        case .leftBracket: 0x2F
        case .rightBracket: 0x30
        case .backslash: 0x31
        case .semicolon: 0x33
        case .quote: 0x34
        case .grave: 0x35
        case .comma: 0x36
        case .period: 0x37
        case .slash: 0x38
        case .f1: 0x3A
        case .f2: 0x3B
        case .f3: 0x3C
        case .f4: 0x3D
        case .f5: 0x3E
        case .f6: 0x3F
        case .f7: 0x40
        case .f8: 0x41
        case .f9: 0x42
        case .f10: 0x43
        case .f11: 0x44
        case .f12: 0x45
        case .home: 0x4A
        case .pageUp: 0x4B
        case .forwardDelete: 0x4C
        case .end: 0x4D
        case .pageDown: 0x4E
        case .right: 0x4F
        case .left: 0x50
        case .down: 0x51
        case .up: 0x52
        }
    }
}

extension USBHIDDevice.Profile {
    // A boot keyboard, with the report descriptor of HID 1.11 appendix E.6.
    static let keyboard = Self(
        product: 0x0001, name: "OSMates USB Keyboard", serial: "1", subclass: 1, bootProtocol: 1,
        reportDescriptor: [
            0x05, 0x01, 0x09, 0x06, 0xA1, 0x01,
            // Eight modifier bits, then a reserved byte.
            0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x08, 0x81, 0x02,
            0x95, 0x01, 0x75, 0x08, 0x81, 0x01,
            // Five LEDs out, padded to a byte.
            0x95, 0x05, 0x75, 0x01, 0x05, 0x08, 0x19, 0x01, 0x29, 0x05, 0x91, 0x02,
            0x95, 0x01, 0x75, 0x03, 0x91, 0x01,
            // Six key codes.
            0x95, 0x06, 0x75, 0x08, 0x15, 0x00, 0x25, 0x65, 0x05, 0x07, 0x19, 0x00, 0x29, 0x65, 0x81, 0x00,
            0xC0,
        ],
        reportLength: 8)

    // An absolute pointer: three buttons, X and Y from 0 to 32767, a wheel and a horizontal pan.
    static let tablet = Self(
        product: 0x0002, name: "OSMates USB Tablet", serial: "2", subclass: 0, bootProtocol: 0,
        reportDescriptor: [
            0x05, 0x01, 0x09, 0x02, 0xA1, 0x01, 0x09, 0x01, 0xA1, 0x00,
            0x05, 0x09, 0x19, 0x01, 0x29, 0x03, 0x15, 0x00, 0x25, 0x01, 0x95, 0x03, 0x75, 0x01, 0x81, 0x02,
            0x95, 0x01, 0x75, 0x05, 0x81, 0x01,
            0x05, 0x01, 0x09, 0x30, 0x09, 0x31, 0x15, 0x00, 0x26, 0xFF, 0x7F, 0x35, 0x00, 0x46, 0xFF, 0x7F,
            0x75, 0x10, 0x95, 0x02, 0x81, 0x02,
            0x05, 0x01, 0x09, 0x38, 0x15, 0x81, 0x25, 0x7F, 0x35, 0x00, 0x45, 0x00, 0x75, 0x08, 0x95, 0x01,
            0x81, 0x06,
            0x05, 0x0C, 0x0A, 0x38, 0x02, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x01, 0x81, 0x06,
            0xC0, 0xC0,
        ],
        reportLength: 7)
}

extension InputAction {
    fileprivate var points: [DisplayPoint] {
        switch self {
        case .press, .type: []
        case .move(let point), .click(let point, _, _), .scroll(let point, _, _): [point]
        case .drag(let start, let end, _): [start, end]
        }
    }
}
