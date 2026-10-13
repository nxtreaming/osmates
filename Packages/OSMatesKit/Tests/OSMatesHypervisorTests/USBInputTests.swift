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

    // HID 1.11 section 5.10: a usage past the declared maximum changes nothing, so keypad = (0x67) and F13 to F24
    // (0x68 to 0x73) need a maximum of 0x73 (ADR-0048).
    @Test func keyboardDescriptorCoversUsagesUpTo0x73() {
        let descriptor = USBHIDDevice.Profile.keyboard.reportDescriptor
        let keys = descriptor.indices.dropLast(15).first {
            Array(descriptor[$0..<$0 + 4]) == [0x95, 0x06, 0x75, 0x08]
        }
        guard let keys else {
            Issue.record("no six key codes in \(descriptor)")
            return
        }
        #expect(
            Array(descriptor[keys + 4..<keys + 16]) == [
                0x15, 0x00, 0x25, 0x73, 0x05, 0x07, 0x19, 0x00, 0x29, 0x73, 0x81, 0x00,
            ])
    }

    @Test(.timeLimit(.minutes(1))) func f13ReachesTheKeyboardReport() async throws {
        let reports = try await keyboardReports(of: .press(Keystroke(.f13)))

        #expect(reports == [Data([0, 0, 0x68, 0, 0, 0, 0, 0]), Data([0, 0, 0, 0, 0, 0, 0, 0])])
    }
}
