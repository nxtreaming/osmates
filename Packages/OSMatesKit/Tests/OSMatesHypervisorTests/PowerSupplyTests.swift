import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesHypervisor

// The battery's and the AC adapter's registers follow the Mac's battery, normalized to 10,000 mWh, and the guest is
// told only what it reads differently (ADR-0050).
@Suite struct PowerSupplyTests {
    typealias Registers = PowerSupply.Registers
    typealias Events = GenericEventDevice.Events

    static func onBattery(_ charge: Int, minutes: Int? = nil) -> HostBattery {
        HostBattery(
            isPresent: true, isOnExternalPower: false, isCharging: false, charge: charge,
            timeToEmpty: minutes.map { .seconds($0 * 60) })
    }

    static func charging(_ charge: Int, minutes: Int? = nil) -> HostBattery {
        HostBattery(
            isPresent: true, isOnExternalPower: true, isCharging: true, charge: charge,
            timeToFull: minutes.map { .seconds($0 * 60) })
    }

    static func onAC(_ charge: Int) -> HostBattery {
        HostBattery(isPresent: true, isOnExternalPower: true, isCharging: false, charge: charge)
    }

    static let discharging = Registers(state: 0x11, rate: 1140, remaining: 5700, adapter: 0)
    static let chargingAt4000 = Registers(state: 0x12, rate: 4000, remaining: 4000, adapter: 1)

    @Test(
        arguments: [
            // The rate makes the guest's estimate the Mac's: 5,700 mWh over 300 minutes.
            (
                onBattery(57, minutes: 300), Registers.absent,
                Registers(state: 0x11, rate: 1140, remaining: 5700, adapter: 0)
            ),
            // While macOS calculates, the rate stays if the battery kept its direction, and is unknown otherwise.
            (onBattery(57), discharging, Registers(state: 0x11, rate: 1140, remaining: 5700, adapter: 0)),
            (
                onBattery(57), Registers(state: 0x10, rate: 0, remaining: 5700, adapter: 1),
                Registers(state: 0x11, rate: 0xFFFF_FFFF, remaining: 5700, adapter: 0)
            ),
            // Never critical.
            (
                onBattery(4, minutes: 20), Registers.absent,
                Registers(state: 0x11, rate: 1200, remaining: 400, adapter: 0)
            ),
            // What is missing over the time to full.
            (
                charging(40, minutes: 90), Registers.absent,
                Registers(state: 0x12, rate: 4000, remaining: 4000, adapter: 1)
            ),
            (charging(40), chargingAt4000, Registers(state: 0x12, rate: 4000, remaining: 4000, adapter: 1)),
            (charging(40), discharging, Registers(state: 0x12, rate: 0xFFFF_FFFF, remaining: 4000, adapter: 1)),
            // On AC without charging, charged or held by macOS's charge limit, it neither charges nor discharges.
            (onAC(100), discharging, Registers(state: 0x10, rate: 0, remaining: 10_000, adapter: 1)),
            (onAC(80), chargingAt4000, Registers(state: 0x10, rate: 0, remaining: 8000, adapter: 1)),
            (
                HostBattery(isPresent: false, isOnExternalPower: true, isCharging: false, charge: 0), discharging,
                Registers.absent
            ),
            (nil, discharging, Registers(state: 0, rate: 0, remaining: 0, adapter: 1)),
            // At least 1 mW while the battery discharges.
            (
                onBattery(1, minutes: 10_000), Registers.absent,
                Registers(state: 0x11, rate: 1, remaining: 100, adapter: 0)
            ),
        ] as [(HostBattery?, Registers, Registers)])
    func registers(battery: HostBattery?, previous: Registers, expected: Registers) {
        #expect(Registers(battery, previous: previous) == expected)
    }

    final class Raised: Sendable {
        let events = Mutex<[Events]>([])
    }

    static func supply(_ battery: HostBattery, raised: Raised) -> PowerSupply {
        PowerSupply(battery: battery) { events in raised.events.withLock { $0.append(events) } }
    }

    @Test(arguments: [
        (onBattery(57, minutes: 300), onBattery(57, minutes: 300), Events()),
        (onBattery(57, minutes: 300), onBattery(56, minutes: 300), Events.batteryStatus),
        (onAC(57), onBattery(57, minutes: 300), Events([.batteryStatus, .adapter])),
        (
            onAC(57), HostBattery(isPresent: false, isOnExternalPower: true, isCharging: false, charge: 0),
            Events([.batteryStatus, .batteryInformation])
        ),
        (onBattery(57, minutes: 300), onBattery(57, minutes: 280), Events.batteryStatus),
    ])
    func notifies(from first: HostBattery, to second: HostBattery, expected: Events) {
        let raised = Raised()
        let supply = Self.supply(first, raised: raised)

        supply.update(second)

        #expect(raised.events.withLock { $0 } == (expected.isEmpty ? [] : [expected]))
    }

    // Each reading of the Mac is taken against the one before, and the guest reads the result.
    @Test func followsTheMacReadingByReading() {
        let raised = Raised()
        let supply = Self.supply(Self.onBattery(57, minutes: 300), raised: raised)
        func registers() -> [UInt64] { [0x0, 0x4, 0x8, 0xC].map { supply.read(at: $0, width: 4) } }
        func taken() -> [Events] {
            raised.events.withLock { events in
                defer { events = [] }
                return events
            }
        }

        supply.update(Self.onBattery(56, minutes: 300))
        #expect(registers() == [0x11, 1120, 5600, 0])
        #expect(taken() == [Events.batteryStatus])

        supply.update(Self.onBattery(56))
        #expect(registers() == [0x11, 1120, 5600, 0])
        #expect(taken().isEmpty)

        supply.update(Self.charging(56, minutes: 90))
        #expect(registers() == [0x12, 2933, 5600, 1])
        #expect(taken() == [Events([.batteryStatus, .adapter])])

        supply.update(Self.charging(56, minutes: 90))
        #expect(taken().isEmpty)
    }

    @Test func theGuestReadsTheRegistersAndWritesNothing() {
        let supply = Self.supply(Self.onBattery(57, minutes: 300), raised: Raised())

        for offset: UInt64 in [0x0, 0x8, 0x10] {
            supply.write(0x1234, at: offset, width: 4)
        }

        #expect(
            [0x0, 0x4, 0x8, 0xC, 0x10, 0x14].map { supply.read(at: $0, width: 4) } == [0x11, 1140, 5700, 0, 0x0F, 0])
    }

    // A machine started on a Mac without a battery has none for its whole run, on AC.
    @Test func withoutABattery() {
        let raised = Raised()
        let supply = PowerSupply(battery: nil) { events in raised.events.withLock { $0.append(events) } }

        supply.update(Self.onBattery(57, minutes: 300))

        #expect([0x0, 0x4, 0x8, 0xC, 0x10].map { supply.read(at: $0, width: 4) } == [0, 0, 0, 1, 0])
        #expect(raised.events.withLock { $0 }.isEmpty)
    }
}
