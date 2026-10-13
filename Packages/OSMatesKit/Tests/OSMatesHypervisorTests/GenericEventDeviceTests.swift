import Foundation
import Synchronization
import Testing

@testable import OSMatesHypervisor

// QEMU's event selector: a read hands over the pending events and clears them; the guest writes nothing (ADR-0050).
@Suite struct GenericEventDeviceTests {
    final class Line: Sendable {
        let levels = Mutex<[Bool]>([])
        let isEnabled = Mutex(true)
    }

    let line: Line
    let device: GenericEventDevice

    init() {
        let line = Line()
        self.line = line
        device = GenericEventDevice(
            line: { level in line.levels.withLock { $0.append(level) } },
            isLineEnabled: { line.isEnabled.withLock { $0 } })
    }

    @Test func aPressIsAnEdgeAndOneRead() {
        device.press()

        #expect(line.levels.withLock { $0 } == [true, false])
        #expect(device.read(at: 0, width: 4) == 0x2)
        #expect(device.read(at: 0, width: 4) == 0)
    }

    // A vCPU runs `_EVT` as soon as the level goes up.
    @Test func theEventsAreInBeforeTheEdge() {
        final class Guest: Sendable {
            let device = Mutex<GenericEventDevice?>(nil)
            let reads = Mutex<[UInt64]>([])
        }
        let guest = Guest()
        let selector = GenericEventDevice(
            line: { level in
                guard level, let device = guest.device.withLock({ $0 }) else { return }
                guest.reads.withLock { $0.append(device.read(at: 0, width: 4)) }
            }, isLineEnabled: { true })
        guest.device.withLock { $0 = selector }
        defer { guest.device.withLock { $0 = nil } }

        selector.press()

        #expect(guest.reads.withLock { $0 } == [0x2])
        #expect(selector.read(at: 0, width: 4) == 0)
    }

    @Test func gathersEventsUntilTheyAreRead() {
        device.raise(.batteryStatus)
        device.raise(.adapter)

        #expect(device.read(at: 0, width: 4) == 0x500)
        #expect(line.levels.withLock { $0 } == [true, false, true, false])
    }

    @Test func ignoresTheGuestsWritesAndOtherRegisters() {
        device.raise(.batteryInformation)

        device.write(0xFFFF_FFFF, at: 0, width: 4)
        device.write(0, at: 0, width: 4)

        #expect(device.read(at: 4, width: 4) == 0)
        #expect(device.read(at: 0, width: 4) == 0x200)
    }

    @Test func aResetDropsWhatIsPending() {
        device.press()

        device.reset()

        #expect(device.read(at: 0, width: 4) == 0)
    }

    // The firmware enables no interrupt and never reads the selector, so the OS after it is not shut down at its first
    // battery event.
    @Test func dropsAPressNoDriverTakes() {
        line.isEnabled.withLock { $0 = false }

        device.press()
        device.raise(.batteryStatus)

        #expect(device.read(at: 0, width: 4) == 0x100)
        #expect(line.levels.withLock { $0 } == [true, false])
    }

    // Linux masks the line while its thread runs `_EVT`.
    @Test func keepsAPressForADriverThatReadTheSelector() {
        line.isEnabled.withLock { $0 = false }
        #expect(device.read(at: 0, width: 4) == 0)

        device.press()

        #expect(device.read(at: 0, width: 4) == 0x2)
    }

    @Test func aResetForgetsTheDriversRead() {
        _ = device.read(at: 0, width: 4)
        line.isEnabled.withLock { $0 = false }

        device.reset()
        device.press()

        #expect(device.read(at: 0, width: 4) == 0)
        #expect(line.levels.withLock { $0 }.isEmpty)
    }

    @Test func losesNoEventRaisedAtOnce() {
        DispatchQueue.concurrentPerform(iterations: 8) { index in
            device.raise(GenericEventDevice.Events(rawValue: 1 << UInt32(8 + index)))
        }

        #expect(device.read(at: 0, width: 4) == 0xFF00)
        #expect(line.levels.withLock { $0 }.count == 16)
    }
}
