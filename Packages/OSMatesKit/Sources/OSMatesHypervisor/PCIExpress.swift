import Foundation
import Synchronization
import os

extension PCIFunction.Capability {
    // PCI Express Base 4.0, 7.5.3, version 2: one lane at 2.5 GT/s, 128-byte payloads, no ASPM, no slot.
    static func express(rootPort: Bool) -> Self {
        var bytes = [UInt8](repeating: 0, count: 0x3C)
        func put(_ value: UInt32, at offset: Int, size: Int) {
            for index in 0..<size {
                bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index))
            }
        }
        bytes[0] = 0x10
        put(2 | (rootPort ? 4 : 0) << 4, at: 0x02, size: 2)
        // Role-Based Error Reporting.
        put(1 << 15, at: 0x04, size: 4)
        // Device Control as after a reset: relaxed ordering and no snoop allowed, 512-byte read requests (7.5.3.4).
        put(1 << 4 | 1 << 11 | 0b010 << 12, at: 0x08, size: 2)
        // ASPM Optionality Compliance; a port also reports its Data Link Layer state and is port 1.
        put(1 | 1 << 4 | 1 << 22 | (rootPort ? 1 << 20 | 1 << 24 : 0), at: 0x0C, size: 4)
        // A common clock; the port's link is up.
        put(1 | 1 << 4 | 1 << 12 | (rootPort ? 1 << 13 : 0), at: 0x12, size: 2)
        put(1 << 1, at: 0x2C, size: 4)
        put(1, at: 0x30, size: 2)
        var writable = [UInt8](repeating: 0, count: 0x3C)
        // Device Control but its bit 15; Link Control's ASPM Control, Common Clock and Extended Synch.
        writable[0x08] = 0xFF
        writable[0x09] = 0x7F
        writable[0x10] = 0b1100_0011
        // Root Control: the SERR enables and PME Interrupt Enable.
        if rootPort { writable[0x1C] = 0x0F }
        var clearable = [UInt8](repeating: 0, count: 0x3C)
        // Device Status: the errors detected.
        clearable[0x0A] = 0x0F
        return Self(bytes, writable: writable, clearable: clearable)
    }
}

// PCI Express Base 4.0, 6.1.6 and 7.5.3.14; a request past PME Pending is dropped, which one requester never reaches.
final class PCIRootPort: PCIFunction, StatefulDevice, @unchecked Sendable {
    let below: any PCIFunction & StatefulDevice
    // Guards Root Status, and the line, which follows it.
    private let events = Mutex(Events())
    // Root Status and the line as last logged, taken only under `events`.
    private let logged = Mutex("")

    private struct Events: Equatable {
        var requester: UInt16?
        var pending: UInt16?
    }

    private static let rootControl = 0x1C
    private static let rootStatus = 0x20

    init(below: any PCIFunction & StatefulDevice, interruptLine: @escaping @Sendable (Bool) -> Void) {
        self.below = below
        super.init(
            vendor: DeviceIdentifiers.rootPort.vendor, device: DeviceIdentifiers.rootPort.device,
            classCode: 0x06_0400, bridge: true, capabilities: [.express(rootPort: true)], interruptLine: interruptLine)
        below.sendPowerEvents { [weak self] in self?.receivePowerEvent() }
    }

    // The capability after the subsystem's.
    private var express: Int { capabilityOffsets[1] }

    var secondaryBus: Int { Int(storedConfiguration(at: 0x19, width: 1)) }

    // Bits 31:20 of the window (PCI-to-PCI Bridge 1.2); a BAR whose end wraps fits in none.
    func forwards(_ address: UInt64, size: UInt64) -> Bool {
        let registers = storedConfiguration(at: 0x20, width: 4)
        let base = (registers & 0xFFF0) << 16
        let limit = (registers >> 16 & 0xFFF0) << 16 | 0xF_FFFF
        let (end, overflows) = address.addingReportingOverflow(size)
        return memoryEnabled && !overflows && base <= limit && address >= base && end <= limit + 1
    }

    // A PM_PME message from the function below, whose Requester ID is the secondary bus with device and function 0.
    func receivePowerEvent() {
        let requester = UInt16(truncatingIfNeeded: secondaryBus) << 8
        events.withLock { events in
            if events.requester == nil {
                events.requester = requester
            } else if events.pending == nil {
                events.pending = requester
            }
            updateLine(events)
        }
    }

    // With `events` held, which orders the levels it drives.
    private func updateLine(_ events: Events) {
        let enabled = storedConfiguration(at: express + Self.rootControl, width: 1) & 1 << 3 != 0
        let line = events.requester != nil && enabled
        raiseInterrupt(line)
        // Each change of Root Status and of INTA, for a wake that never reaches the guest (ADR-0178).
        func hex(_ id: UInt16?) -> String { id.map { String(format: "%04x", $0) } ?? "none" }
        let state =
            "PME requester \(hex(events.requester)), pending \(hex(events.pending)), PME interrupt "
            + "\(enabled ? "enabled" : "disabled"), INTA \(line ? "asserted" : "deasserted")"
        let changed = logged.withLock { last in
            defer { last = state }
            return last != state
        }
        if changed { Self.powerLog.notice("PCI root port \(self.secondaryBus): \(state, privacy: .public)") }
    }

    override func readDeviceConfiguration(at offset: Int, width: Int) -> UInt64? {
        let status = express + Self.rootStatus
        guard offset < status + 4, offset + width > status else { return nil }
        let stored = storedConfiguration(at: offset, width: width)
        let value = events.withLock { events -> UInt64 in
            guard let requester = events.requester else { return 0 }
            return UInt64(requester) | 1 << 16 | (events.pending != nil ? 1 << 17 : 0)
        }
        return (0..<width).reduce(0) { result, index in
            let register = offset + index
            let byte =
                (status..<status + 4).contains(register)
                ? value >> (8 * (register - status)) & 0xFF : stored >> (8 * index) & 0xFF
            return result | byte << (8 * index)
        }
    }

    override func configurationWritten(_ value: UInt64, at offset: Int, width: Int) {
        let written = offset..<offset + width
        func byte(_ register: Int) -> UInt8? {
            written.contains(register) ? UInt8(truncatingIfNeeded: value >> (8 * (register - offset))) : nil
        }
        // PME Status is write-1-to-clear, and a request that waited takes its place.
        let clears = byte(express + Self.rootStatus + 2).map { $0 & 1 != 0 } ?? false
        if clears || written.contains(express + Self.rootControl) || written.contains(0x05) {
            events.withLock { events in
                if clears, events.requester != nil {
                    events.requester = events.pending
                    events.pending = nil
                }
                updateLine(events)
            }
        }
        // Secondary Bus Reset resets what is below.
        if let control = byte(0x3E), control & 1 << 6 != 0 {
            below.reset()
        }
    }

    // A conventional reset of the port is one of the hierarchy below it too.
    override func resetDevice() {
        events.withLock { $0 = Events() }
        below.reset()
    }

    // MARK: - Saved state (ADR-0064)

    struct SavedState: Codable, Equatable, Sendable {
        var function: PCIFunction.SavedState
        var requester: UInt16?
        var pending: UInt16?
        var below: DeviceState
    }

    func capture() throws -> DeviceState {
        let (requester, pending) = events.withLock { ($0.requester, $0.pending) }
        return .rootPort(
            SavedState(
                function: capturedFunction(), requester: requester, pending: pending, below: try below.capture()))
    }

    func restore(_ saved: DeviceState) throws {
        guard case .rootPort(let saved) = saved else { throw DeviceState.mismatch("the PCI Express root port", saved) }
        guard saved.requester != nil || saved.pending == nil else {
            throw DeviceState.invalid("the PCI Express root port", "has a PME pending without one held")
        }
        try restoreFunction(saved.function)
        try below.restore(saved.below)
        events.withLock { events in
            events = Events(requester: saved.requester, pending: saved.pending)
            updateLine(events)
        }
    }
}
