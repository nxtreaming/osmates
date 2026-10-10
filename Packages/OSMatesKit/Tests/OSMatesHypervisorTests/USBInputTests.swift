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

    @Test func aModifierAlreadyHeldStaysHeldAfterAKeystroke() async throws {
        _ = try await keyboardReports(of: .keyDown(.shift))

        let keystroke = try await keyboardReports(of: .press(Keystroke(.a, modifiers: [.shift])))

        // Shift is bit 1 of the first byte, and A is usage 4.
        #expect(keystroke == [Data([0x02, 0, 0x04, 0, 0, 0, 0, 0]), Data([0x02, 0, 0, 0, 0, 0, 0, 0])])
    }
}
