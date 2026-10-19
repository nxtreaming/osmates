import Foundation
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesHypervisor

@Suite struct USBInputTests {
    let input = USBInput()

    init() {
        for device in [input.keyboard, input.tablet] {
            _ = device.control(USBSetup(requestType: 0x00, request: 0x09, value: 1), data: Data())
        }
    }

    // The guest polls from its own thread, as vCPUs do, the keyboard before the tablet each time it looks.
    @Test func aShiftClickReachesTheGuestInOrder() async throws {
        let input = input
        let taken = Mutex<[String]>([])
        let deadline = ContinuousClock.now + .seconds(10)
        Thread {
            while taken.withLock({ $0.count }) < 5, ContinuousClock.now < deadline {
                if case .completed(let report) = input.keyboard.transferIn(endpoint: 1, length: 8) {
                    taken.withLock { $0.append(report[0] == 0 ? "shift up" : "shift down") }
                }
                if case .completed(let report) = input.tablet.transferIn(endpoint: 1, length: 7) {
                    taken.withLock { $0.append(report[0] == 0 ? "pointer" : "button down") }
                }
                usleep(1000)
            }
        }.start()

        try await input.perform(
            .click(at: DisplayPoint(x: 10, y: 10), button: .left, count: 1, modifiers: [.shift]), width: 800,
            height: 600)
        while taken.withLock({ $0.count }) < 5, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }

        #expect(taken.withLock { $0 } == ["shift down", "pointer", "button down", "pointer", "shift up"])
    }

    static func configure(_ input: USBInput, armed: Bool) {
        for device in [input.keyboard, input.tablet] {
            _ = device.control(USBSetup(requestType: 0x00, request: 0x09, value: 1), data: Data())
            if armed {
                _ = device.control(USBSetup(requestType: 0x00, request: 0x03, value: 1), data: Data())
            }
        }
    }

    // The guest polls the keyboard, then the tablet, every millisecond. It resumes the keyboard's port 300 ms after
    // input starts waking it, longer than `idleTimeout`, and takes its reports 20 ms after that (ADR-0059).
    static func takenAcrossAWake(_ actions: [InputAction], count: Int) async throws -> [String] {
        let input = USBInput()
        configure(input, armed: true)
        input.keyboard.setSuspended(true)
        let taken = Mutex<[String]>([])
        let deadline = ContinuousClock.now + .seconds(30)
        Thread {
            var wakingSince: ContinuousClock.Instant?
            var resumedAt: ContinuousClock.Instant?
            while taken.withLock({ $0.count }) < count, ContinuousClock.now < deadline {
                if wakingSince == nil, input.keyboard.isWaking {
                    wakingSince = .now
                }
                if resumedAt == nil, let since = wakingSince, ContinuousClock.now - since >= .milliseconds(300) {
                    input.keyboard.setSuspended(false)
                    resumedAt = .now
                }
                if let resumed = resumedAt, ContinuousClock.now - resumed >= .milliseconds(20),
                    case .completed(let report) = input.keyboard.transferIn(endpoint: 1, length: 8)
                {
                    let name = report == USBInput.keyboardReport(modifiers: 0) ? "keys up" : "keys down"
                    taken.withLock { $0.append(name) }
                }
                if case .completed(let report) = input.tablet.transferIn(endpoint: 1, length: 7) {
                    taken.withLock { $0.append(report[0] == 0 ? "pointer" : "button down") }
                }
                usleep(1000)
            }
        }.start()

        for action in actions {
            try await input.perform(action, width: 800, height: 600)
        }
        while taken.withLock({ $0.count }) < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        return taken.withLock { $0 }
    }

    @Test(.timeLimit(.minutes(1))) func aShiftClickKeepsItsOrderWhileTheKeyboardWakes() async throws {
        let click = InputAction.click(at: DisplayPoint(x: 10, y: 10), button: .left, count: 1, modifiers: [.shift])

        let taken = try await Self.takenAcrossAWake([click], count: 5)

        #expect(taken == ["keys down", "pointer", "button down", "pointer", "keys up"])
    }

    // `keyboard-wake`'s shape: keys, then a move in the next action.
    @Test(.timeLimit(.minutes(1))) func keysThenAMoveKeepTheirOrderWhileTheKeyboardWakes() async throws {
        let taken = try await Self.takenAcrossAWake([.type("ab"), .move(to: DisplayPoint(x: 10, y: 10))], count: 5)

        #expect(taken == ["keys down", "keys up", "keys down", "keys up", "pointer"])
    }

    // A device the guest never resumes holds the other device's input for the wake timeout, not longer.
    @Test(.timeLimit(.minutes(1))) func stopsWaitingForADeviceThatDoesNotWake() async throws {
        let input = USBInput(wakeTimeout: .milliseconds(200))
        Self.configure(input, armed: true)
        input.keyboard.setSuspended(true)
        input.keyboard.send(USBInput.keyboardReport(modifiers: 0, keys: [0x04]))
        #expect(input.keyboard.isWaking)

        let started = ContinuousClock.now
        try await input.perform(.move(to: DisplayPoint(x: 10, y: 10)), width: 800, height: 600)
        let waited = ContinuousClock.now - started

        #expect(waited >= .milliseconds(200) && waited < .seconds(5), "\(waited)")
        #expect(
            input.tablet.transferIn(endpoint: 1, length: 7)
                == .completed(USBInput.tabletReport(DisplayPoint(x: 10, y: 10), width: 800, height: 600, buttons: 0)))
    }

    // More reports than the keyboard's queue holds, for a guest that takes them slower than input makes them: none is
    // lost, and the action ends once the guest has them all (FX-33).
    @Test(.timeLimit(.minutes(1))) func waitsForRoomAndForTheGuestToTakeEveryReport() async throws {
        let text = String(repeating: "abcdefghijklmnopqrstuvwxyz", count: 24)
        let expected = try USKeyboardLayout.keystrokes(typing: text).flatMap {
            [
                USBInput.keyboardReport(modifiers: 0, keys: [USBInput.usage($0.key)]),
                USBInput.keyboardReport(modifiers: 0),
            ]
        }
        #expect(expected.count > USBHIDDevice.queueLimit)
        let input = input
        let taken = Mutex<[Data]>([])
        let deadline = ContinuousClock.now + .seconds(30)
        Thread {
            while taken.withLock({ $0.count }) < expected.count, ContinuousClock.now < deadline {
                if case .completed(let report) = input.keyboard.transferIn(endpoint: 1, length: 8) {
                    taken.withLock { $0.append(report) }
                }
                usleep(20)
            }
        }.start()

        try await input.perform(.type(text), width: 800, height: 600)

        #expect(input.keyboard.backlog.waiting == 0)
        while taken.withLock({ $0.count }) < expected.count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(taken.withLock { $0 } == expected)
    }

    // A guest that takes none of the keyboard's reports holds input once, not at every action.
    @Test(.timeLimit(.minutes(1))) func waitsOnceForAGuestThatTakesNothing() async throws {
        let start = ContinuousClock.now
        try await input.perform(.press(Keystroke(.a)), width: 800, height: 600)
        let first = ContinuousClock.now - start
        try await input.perform(.press(Keystroke(.b)), width: 800, height: 600)
        let second = ContinuousClock.now - start - first

        #expect(first >= USBInput.idleTimeout && second < USBInput.idleTimeout, "\(first), \(second)")
        #expect(input.keyboard.backlog.waiting == 4)
    }

    // The keyboard's reports for an action that uses no other device.
    func keyboardReports(of action: InputAction) async throws -> [Data] {
        try await input.perform(action, width: 800, height: 600)
        var taken: [Data] = []
        while case .completed(let report) = input.keyboard.transferIn(endpoint: 1, length: 8) {
            taken.append(report)
        }
        return taken
    }

    func tabletReports() -> [Data] {
        var taken: [Data] = []
        while case .completed(let report) = input.tablet.transferIn(endpoint: 1, length: 7) {
            taken.append(report)
        }
        return taken
    }

    // Windows moves its pointer when the mode changes, so the engine no longer knows where it is (ADR-0044).
    @Test(.timeLimit(.minutes(1))) func forgetsThePointerWhenTheModeChanges() async throws {
        try await input.perform(.move(to: DisplayPoint(x: 1500, y: 900)), width: 1600, height: 1000)
        _ = tabletReports()

        input.forgetPointer()

        #expect(input.pointer == nil && tabletReports().isEmpty, "no report goes to the guest")
        try await input.perform(.move(to: DisplayPoint(x: 1279, y: 799)), width: 1280, height: 800)
        let expected = USBInput.tabletReport(DisplayPoint(x: 1279, y: 799), width: 1280, height: 800, buttons: 0)
        #expect(tabletReports() == [expected] && input.pointer == DisplayPoint(x: 1279, y: 799))
    }

    @Test func aModifierAlreadyHeldStaysHeldAfterAKeystroke() async throws {
        _ = try await keyboardReports(of: .keyDown(.shift))

        let keystroke = try await keyboardReports(of: .press(Keystroke(.a, modifiers: [.shift])))

        // Shift is bit 1 of the first byte, and A is usage 4.
        #expect(keystroke == [Data([0x02, 0, 0x04, 0, 0, 0, 0, 0]), Data([0x02, 0, 0, 0, 0, 0, 0, 0])])
    }

    // The key array's Logical and Usage Maximum, read item by item (HID 1.11 section 6.2.2): Logical values are
    // signed, so 255 needs a two-byte item; usages are unsigned.
    static func keyArrayMaximums() -> (logical: Int, usage: Int)? {
        let descriptor = USBHIDDevice.Profile.keyboard.reportDescriptor
        var index = 0
        var logical = 0
        var usage = 0
        var count = 0
        var size = 0
        while index < descriptor.count {
            let prefix = descriptor[index]
            let length = [0, 1, 2, 4][Int(prefix & 0x03)]
            let bytes = Array(descriptor[index + 1..<index + 1 + length])
            let unsigned = bytes.reversed().reduce(0) { $0 << 8 | Int($1) }
            let signed = bytes.last.map { $0 & 0x80 != 0 ? unsigned - (1 << (8 * length)) : unsigned } ?? 0
            switch prefix & 0xFC {
            case 0x24: logical = signed
            case 0x28: usage = unsigned
            case 0x94: count = unsigned
            case 0x74: size = unsigned
            case 0x80 where count == 6 && size == 8: return (logical, usage)
            default: break
            }
            index += 1 + length
        }
        return nil
    }

    // HID 1.11 section 5.10: a usage past the declared maximum changes nothing, so the ISO and JIS usages need it past
    // 0x91 (ADR-0054).
    @Test func descriptorDeclaresUsagesUpTo0xFF() throws {
        let maximums = try #require(Self.keyArrayMaximums())
        #expect(maximums.logical == 0xFF && maximums.usage == 0xFF)
    }

    @Test func everyKeysUsageIsInTheDeclaredRange() throws {
        let maximums = try #require(Self.keyArrayMaximums())
        for key in Key.allCases where key.modifier == nil {
            let usage = Int(USBInput.usage(key))
            #expect(usage <= maximums.logical && usage <= maximums.usage, "\(key)")
        }
    }

    // The boot report the firmware reads stays: modifiers, a reserved byte and six keys.
    @Test func bootReportLayoutIsUnchanged() {
        let profile = USBHIDDevice.Profile.keyboard
        #expect(profile.subclass == 1 && profile.bootProtocol == 1 && profile.reportLength == 8)
        #expect(USBInput.keyboardReport(modifiers: 0x08, keys: [0x64]) == Data([0x08, 0, 0x64, 0, 0, 0, 0, 0]))
    }

    @Test(.timeLimit(.minutes(1))) func reportsTheISOAndJISUsages() async throws {
        let usages: [(Key, UInt8)] = [
            (.intlBackslash, 0x64), (.keypadComma, 0x85), (.intlRo, 0x87), (.kanaMode, 0x88), (.intlYen, 0x89),
            (.convert, 0x8A), (.nonConvert, 0x8B), (.lang1, 0x90), (.lang2, 0x91),
        ]
        for (key, usage) in usages {
            let reports = try await keyboardReports(of: .press(Keystroke(key)))
            #expect(reports == [Data([0, 0, usage, 0, 0, 0, 0, 0]), Data([0, 0, 0, 0, 0, 0, 0, 0])], "\(key)")
        }
    }

    @Test(.timeLimit(.minutes(1))) func f13ReachesTheKeyboardReport() async throws {
        let reports = try await keyboardReports(of: .press(Keystroke(.f13)))

        #expect(reports == [Data([0, 0, 0x68, 0, 0, 0, 0, 0]), Data([0, 0, 0, 0, 0, 0, 0, 0])])
    }
}
