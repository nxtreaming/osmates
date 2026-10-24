import OSMatesDomain
import Synchronization

// QEMU's proposed battery registers, in memory and normalized to 10,000 mWh, and both devices' `_STA` (ADR-0050).
final class PowerSupply: MMIODevice {
    static let designCapacity: UInt32 = 10_000
    static let designVoltage: UInt32 = 12_000
    static let warningCapacity: UInt32 = 1_000
    // Never critical: the Mac's own low-battery sleep holds the machine.
    static let lowCapacity: UInt32 = 0
    static let unknown = UInt32.max
    static let registerNames = ["BSTA", "BRTE", "BCRG", "PWRS", "PSTA"]

    // `_BST`'s state, rate (mW) and remaining capacity (mWh), and `_PSR`.
    struct Registers: Codable, Equatable, Sendable {
        static let discharging: UInt32 = 1 << 0
        static let charging: UInt32 = 1 << 1
        static let present: UInt32 = 1 << 4
        static let absent = Registers(state: 0, rate: 0, remaining: 0, adapter: 1)

        var state: UInt32
        var rate: UInt32
        var remaining: UInt32
        var adapter: UInt32
    }

    let base = MemoryMap.powerSupply
    let size = MemoryMap.deviceSize
    // 0x0F, present, enabled, shown and working, when the Mac had a battery as the machine started; for the whole run,
    // and for a restored one, as the guest saw them.
    private let state: Mutex<(devices: UInt32, registers: Registers)>
    private let raise: @Sendable (GenericEventDevice.Events) -> Void

    init(battery: HostBattery?, raise: @escaping @Sendable (GenericEventDevice.Events) -> Void) {
        state = Mutex((battery == nil ? 0 : 0x0F, Registers(battery, previous: .absent)))
        self.raise = raise
    }

    var devices: UInt32 {
        state.withLock { $0.devices }
    }

    struct SavedState: Codable, Equatable, Sendable {
        var devices: UInt32
        var registers: Registers
    }

    func capture() -> DeviceState {
        state.withLock { .powerSupply(SavedState(devices: $0.devices, registers: $0.registers)) }
    }

    // The Mac's battery may differ now; the update that follows the restore tells the guest.
    func restore(_ saved: DeviceState) throws {
        guard case .powerSupply(let saved) = saved else {
            throw DeviceState.mismatch("the battery and the AC adapter", saved)
        }
        guard saved.devices == 0 || saved.devices == 0x0F else {
            throw DeviceState.invalid("the battery and the AC adapter", "have a status of \(saved.devices)")
        }
        state.withLock { $0 = (saved.devices, saved.registers) }
    }

    func read(at offset: UInt64, width: Int) -> UInt64 {
        let (devices, registers) = state.withLock { ($0.devices, $0.registers) }
        return switch offset {
        case 0x00: UInt64(registers.state)
        case 0x04: UInt64(registers.rate)
        case 0x08: UInt64(registers.remaining)
        case 0x0C: UInt64(registers.adapter)
        case 0x10: UInt64(devices)
        default: 0
        }
    }

    func write(_ value: UInt64, at offset: UInt64, width: Int) {}

    // Notifies only what the guest reads differently: every change of `_BST` notifies, so `_BTP` keeps nothing.
    func update(_ battery: HostBattery?) {
        let events = state.withLock { state -> GenericEventDevice.Events in
            guard state.devices != 0 else { return [] }
            let registers = state.registers
            let next = Registers(battery, previous: registers)
            defer { state.registers = next }
            var events: GenericEventDevice.Events = []
            if next.state & Registers.present != registers.state & Registers.present {
                events.insert(.batteryInformation)
            }
            if next.adapter != registers.adapter {
                events.insert(.adapter)
            }
            if next != registers {
                events.insert(.batteryStatus)
            }
            return events
        }
        if !events.isEmpty {
            raise(events)
        }
    }
}

extension PowerSupply.Registers {
    // The rate makes the guest's estimate macOS's; while macOS calculates, it stays as it was if the battery kept
    // its direction.
    init(_ battery: HostBattery?, previous: Self) {
        guard let battery, battery.isPresent else {
            self = .absent
            return
        }
        let remaining = UInt32(min(max(battery.charge, 0), 100)) * 100
        let direction: UInt32
        let estimate: Duration?
        // What is left over the time to empty, or what is missing over the time to full.
        let energy: UInt32
        if !battery.isOnExternalPower {
            direction = Self.discharging
            estimate = battery.timeToEmpty
            energy = remaining
        } else if battery.isCharging {
            direction = Self.charging
            estimate = battery.timeToFull
            energy = PowerSupply.designCapacity - remaining
        } else {
            direction = 0
            estimate = nil
            energy = 0
        }
        state = Self.present | direction
        self.remaining = remaining
        adapter = battery.isOnExternalPower ? 1 : 0
        if direction == 0 {
            rate = 0
        } else if let seconds = estimate?.components.seconds, seconds > 0 {
            rate = UInt32(min(max(Int64(energy) * 3600 / seconds, 1), Int64(PowerSupply.unknown) - 1))
        } else if previous.state & direction != 0, previous.rate != PowerSupply.unknown {
            rate = previous.rate
        } else {
            rate = PowerSupply.unknown
        }
    }
}
