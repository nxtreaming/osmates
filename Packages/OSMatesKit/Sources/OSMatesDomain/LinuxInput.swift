// Linux's input events by the numbers of linux/input-event-codes.h, in the 8 bytes of virtio-input's
// virtio_input_event (VIRTIO 1.3, 5.8.6.1): type, code and value, little endian. The guest agent's input connection
// carries them both ways: the keyboard's and the tablet's to the guest, the keyboard's lights back (ADR-0175).
public struct LinuxInputEvent: Hashable, Sendable, CustomStringConvertible {
    public var type: UInt16
    public var code: UInt16
    public var value: Int32

    public static let size = 8

    public static let synchronization: UInt16 = 0x00
    public static let keyType: UInt16 = 0x01
    public static let relativeType: UInt16 = 0x02
    public static let absoluteType: UInt16 = 0x03
    public static let ledType: UInt16 = 0x11

    // SYN_REPORT, which ends what changed together.
    public static let report = LinuxInputEvent(type: synchronization, code: 0, value: 0)

    public init(type: UInt16, code: UInt16, value: Int32) {
        self.type = type
        self.code = code
        self.value = value
    }

    public init?(_ bytes: some Collection<UInt8>) {
        guard bytes.count == Self.size else { return nil }
        let byte = Array(bytes)
        type = UInt16(byte[0]) | UInt16(byte[1]) << 8
        code = UInt16(byte[2]) | UInt16(byte[3]) << 8
        value = Int32(
            bitPattern: UInt32(byte[4]) | UInt32(byte[5]) << 8 | UInt32(byte[6]) << 16 | UInt32(byte[7]) << 24)
    }

    public var bytes: [UInt8] {
        let raw = UInt32(bitPattern: value)
        return [
            UInt8(type & 0xFF), UInt8(type >> 8), UInt8(code & 0xFF), UInt8(code >> 8), UInt8(raw & 0xFF),
            UInt8(raw >> 8 & 0xFF), UInt8(raw >> 16 & 0xFF), UInt8(raw >> 24),
        ]
    }

    public static func key(_ code: UInt16, isDown: Bool) -> LinuxInputEvent {
        LinuxInputEvent(type: keyType, code: code, value: isDown ? 1 : 0)
    }

    public static func relative(_ axis: UInt16, _ value: Int32) -> LinuxInputEvent {
        LinuxInputEvent(type: relativeType, code: axis, value: value)
    }

    public static func absolute(_ axis: UInt16, _ value: Int32) -> LinuxInputEvent {
        LinuxInputEvent(type: absoluteType, code: axis, value: value)
    }

    public var description: String { "\(type):\(code)=\(value)" }
}

// What the guest agent's two devices have (ADR-0175): a keyboard of every key code below the buttons, and an
// absolute tablet with five buttons, two wheels in whole and high-resolution units, and X and Y from 0 to 32767,
// which the guest scales to its display's size, as for QEMU's virtio tablet.
public enum LinuxInputDevices {
    public static let keyCodes: ClosedRange<UInt16> = 1...248
    public static let buttonCodes: ClosedRange<UInt16> = 0x110...0x114
    public static let tabletMaximum: Int32 = 32767
    // REL_WHEEL_HI_RES counts 120 a notch, as Linux's HID input does.
    public static let unitsPerNotch = 120

    public static let horizontalWheel: UInt16 = 0x06
    public static let wheel: UInt16 = 0x08
    public static let wheelHighResolution: UInt16 = 0x0B
    public static let horizontalWheelHighResolution: UInt16 = 0x0C

    public static let x: UInt16 = 0x00
    public static let y: UInt16 = 0x01

    public static let capsLock: UInt16 = 0x01
    // LED_MAX: a keyboard has at most 16 lights.
    public static let ledMaximum: UInt16 = 0x0F

    // BTN_LEFT, BTN_RIGHT, BTN_MIDDLE, BTN_SIDE and BTN_EXTRA, which libinput takes as back and forward.
    public static func code(of button: MouseButton) -> UInt16 {
        switch button {
        case .left: 0x110
        case .right: 0x111
        case .middle: 0x112
        case .back: 0x113
        case .forward: 0x114
        }
    }

    // The centre of a guest pixel on the tablet's axis.
    public static func position(_ pixel: Int, of size: Int) -> Int32 {
        Int32(((Double(pixel) + 0.5) / Double(max(size, 1)) * Double(tabletMaximum)).rounded())
    }
}

// The Linux key code of a key, from the usage the engine's USB keyboard reports for it, by Linux's own table of the
// Keyboard/Keypad page, hid_keyboard in drivers/hid/hid-input.c, so that a guest gets each key as from a USB keyboard.
public enum LinuxKeyCodes {
    public static func code(of key: Key) -> UInt16 {
        UInt16(usages[Int(KeyboardUsage.of(key))])
    }

    public static func code(ofUsage usage: UInt8) -> UInt16? {
        let code = usages[Int(usage)]
        return code == 0 ? nil : UInt16(code)
    }

    // hid_keyboard[256], with its KEY_UNKNOWN as 0.
    private static let usages: [UInt8] = [
        0, 0, 0, 0, 30, 48, 46, 32, 18, 33, 34, 35, 23, 36, 37, 38,
        50, 49, 24, 25, 16, 19, 31, 20, 22, 47, 17, 45, 21, 44, 2, 3,
        4, 5, 6, 7, 8, 9, 10, 11, 28, 1, 14, 15, 57, 12, 13, 26,
        27, 43, 43, 39, 40, 41, 51, 52, 53, 58, 59, 60, 61, 62, 63, 64,
        65, 66, 67, 68, 87, 88, 99, 70, 119, 110, 102, 104, 111, 107, 109, 106,
        105, 108, 103, 69, 98, 55, 74, 78, 96, 79, 80, 81, 75, 76, 77, 71,
        72, 73, 82, 83, 86, 127, 116, 117, 183, 184, 185, 186, 187, 188, 189, 190,
        191, 192, 193, 194, 134, 138, 130, 132, 128, 129, 131, 137, 133, 135, 136, 113,
        115, 114, 0, 0, 0, 121, 0, 89, 93, 124, 92, 94, 95, 0, 0, 0,
        122, 123, 90, 91, 85, 0, 0, 0, 0, 0, 0, 0, 111, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 179, 180, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 111, 0, 0, 0, 0, 0, 0, 0,
        29, 42, 56, 125, 97, 54, 100, 126, 164, 166, 165, 163, 161, 115, 114, 113,
        150, 158, 159, 128, 136, 177, 178, 176, 142, 152, 173, 140, 0, 0, 0, 0,
    ]
}
