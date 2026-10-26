import Foundation
import Hypervisor

@testable import OSMatesHypervisor

// Saved states of the shapes a machine on this engine has, for the tests of saving and restoring (ADR-0064).
enum SavedStates {
    static let layout = InterruptController.Layout(
        interruptCount: 160, redistributorRegion: HypervisorLimitsTests.region)
    static let vectorLength = 64

    static let processor = ProcessorIdentity(
        midr: 0x610F_0490, cacheType: 0x8444_C004, cacheLevels: 0x0A20_0023, zeroBlock: 0x4,
        features: [
            "ID_AA64PFR0_EL1": 0x0001_0000_1100_1111, "ID_AA64ISAR0_EL1": 0x0221_1001_1121_0120,
            "ID_AA64MMFR0_EL1": 0x0000_0000_0010_1122, "ID_AA64DFR0_EL1": 0x0000_0000_1010_1106,
        ])

    static func host(cpuCount: Int = 2, streamingVectorLength: Int? = vectorLength) -> MachineState.Host {
        MachineState.Host(
            processor: processor, cpuCount: cpuCount, interrupts: layout, streamingVectorLength: streamingVectorLength,
            systemRegisters: Set(VirtualCPU.savedRegisters.map { UInt32($0.register.rawValue) }))
    }

    static func cpu(_ index: Int, streaming: Bool = true) -> VirtualCPU.SavedState {
        let length = vectorLength
        return VirtualCPU.SavedState(
            registers: (0..<35).map { UInt64(index) << 56 | UInt64($0) },
            vectors: Data((0..<512).map { UInt8(truncatingIfNeeded: $0 + index) }),
            systemRegisters: [
                RegisterValue(id: UInt32(HV_SYS_REG_SCTLR_EL1.rawValue), value: 0x30D0_0980),
                RegisterValue(id: UInt32(HV_SYS_REG_TTBR1_EL1.rawValue), value: .max),
                RegisterValue(id: UInt32(HV_SYS_REG_CNTV_CVAL_EL0.rawValue), value: 0x8000_0000_0000_0001),
                RegisterValue(id: UInt32(HV_SYS_REG_CNTP_CVAL_EL0.rawValue), value: .max),
            ],
            interface: VirtualCPU.savedInterfaceRegisters.map {
                RegisterValue(id: UInt32($0.rawValue), value: UInt64(index))
            },
            runningPriority: 0xC0, hasPendingError: index == 1,
            matrix: VirtualCPU.SMEState(
                isStreaming: streaming, hasArrayStorage: true,
                vectors: streaming ? (0..<32).map { Data(repeating: UInt8($0), count: length) } : [],
                predicates: streaming ? (0..<16).map { Data(repeating: UInt8($0), count: length / 8) } : [],
                array: Data(repeating: 0xAB, count: length * length), lookupTable: Data(repeating: 0xCD, count: 64)),
            isTimerMasked: index == 0, isTimerInjected: index == 0,
            power: index == 0
                ? .on(generation: 3)
                : .off(start: VirtualCPU.FirmwareStart(entry: 0x4000_0000, context: 0x4100_0000, generation: 3)))
    }

    static let distributor = InterruptController.Distributor(
        control: 0x12, groups: [UInt64](repeating: 0xFFFF_FFFF, count: 4), enabled: [0, 0x200, 0, 1],
        pending: [0x400, 0, 0, 0], active: [0x100, 0, 0, 0], priorities: [UInt64](repeating: 0x8080_A0A0, count: 32),
        configurations: [UInt64](repeating: 0xAAAA_0000, count: 8), routes: (32..<160).map { UInt64($0 % 2) })

    static func redistributor(_ index: Int) -> InterruptController.Redistributor {
        InterruptController.Redistributor(
            group: 0xFFFF_FFFF, enabled: 1 << 27 | UInt64(index), pending: 1 << 3, active: 0,
            priorities: [UInt64](repeating: 0x8080_8080, count: 8), configurations: [0xAAAA_AAAA, 0])
    }

    static func state(cpuCount: Int = 2) -> MachineState {
        MachineState(
            savedAt: Date(timeIntervalSince1970: 1_792_000_000), hostBuild: "26A434", processor: processor,
            guestCounter: 0xFFFF_FFFF_FFFF_FF00, resets: 3,
            interruptController: InterruptController.SavedState(
                data: Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 * 7) }), distributor: distributor,
                redistributors: (0..<cpuCount).map(redistributor), redistributorRegion: layout.redistributorRegion),
            cpus: (0..<cpuCount).map { cpu($0, streaming: $0 == 0) })
    }
}
