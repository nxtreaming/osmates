import Foundation
import Hypervisor

// The GICv3 that Hypervisor.framework provides in the kernel, its distributor and MSI frame where QEMU's virt machine
// has them, its redistributors where their region fits (ADR-0018).
struct InterruptController: Sendable {
    let distributorSize: UInt64
    let firstSPI: UInt32
    let messageFrameSize: UInt64
    // The SPIs that message-signaled interrupts raise, above the ones wired to devices.
    let messageInterrupts: Range<UInt32>
    let layout: Layout

    init() throws {
        var distributorSize = 0
        var redistributorRegionSize = 0
        var distributorAlignment = 0
        var redistributorAlignment = 0
        try check(hv_gic_get_distributor_size(&distributorSize), "hv_gic_get_distributor_size")
        // Every vCPU the framework supports has its redistributor there, whatever this machine has.
        try check(
            hv_gic_get_redistributor_region_size(&redistributorRegionSize), "hv_gic_get_redistributor_region_size")
        try HypervisorLimits.checkRedistributorRegion(UInt64(redistributorRegionSize))
        try check(hv_gic_get_distributor_base_alignment(&distributorAlignment), "hv_gic_get_distributor_base_alignment")
        try check(
            hv_gic_get_redistributor_base_alignment(&redistributorAlignment), "hv_gic_get_redistributor_base_alignment")
        var messageFrameSize = 0
        var messageFrameAlignment = 0
        try check(hv_gic_get_msi_region_size(&messageFrameSize), "hv_gic_get_msi_region_size")
        try check(hv_gic_get_msi_region_base_alignment(&messageFrameAlignment), "hv_gic_get_msi_region_base_alignment")
        var firstSPI: UInt32 = 0
        var count: UInt32 = 0
        try check(hv_gic_get_spi_interrupt_range(&firstSPI, &count), "hv_gic_get_spi_interrupt_range")
        guard MemoryMap.gicDistributor % UInt64(distributorAlignment) == 0,
            MemoryMap.gicRedistributors % UInt64(redistributorAlignment) == 0,
            MemoryMap.gicMessageFrame % UInt64(messageFrameAlignment) == 0,
            MemoryMap.gicMessageFrame + UInt64(messageFrameSize) <= MemoryMap.uart,
            MemoryMap.gicDistributor + UInt64(distributorSize) <= MemoryMap.gicMessageFrame,
            count >= Self.wiredInterrupts + Self.messageInterruptCount
        else { throw HypervisorError.unsupported("this host's interrupt controller layout") }
        let messageInterrupts =
            firstSPI + Self.wiredInterrupts..<firstSPI + Self.wiredInterrupts + Self.messageInterruptCount

        let configuration = hv_gic_config_create()
        try check(
            hv_gic_config_set_distributor_base(configuration, MemoryMap.gicDistributor),
            "hv_gic_config_set_distributor_base")
        try check(
            hv_gic_config_set_redistributor_base(configuration, MemoryMap.gicRedistributors),
            "hv_gic_config_set_redistributor_base")
        try check(
            hv_gic_config_set_msi_region_base(configuration, MemoryMap.gicMessageFrame),
            "hv_gic_config_set_msi_region_base")
        try check(
            hv_gic_config_set_msi_interrupt_range(
                configuration, messageInterrupts.lowerBound, UInt32(messageInterrupts.count)),
            "hv_gic_config_set_msi_interrupt_range")
        try check(hv_gic_create(configuration), "hv_gic_create")

        self.distributorSize = UInt64(distributorSize)
        self.firstSPI = firstSPI
        self.messageFrameSize = UInt64(messageFrameSize)
        self.messageInterrupts = messageInterrupts
        layout = Layout(
            interruptCount: firstSPI + count,
            redistributorRegion: RedistributorRegion(
                base: MemoryMap.gicRedistributors, size: UInt64(redistributorRegionSize)))
    }

    // SPIs 0 to 63 are for devices with interrupt lines, as on QEMU's virt machine.
    private static let wiredInterrupts: UInt32 = 64
    private static let messageInterruptCount: UInt32 = 64

    // Where a device writes an SPI's number to raise it (GICv2m's GICM_SETSPI_NSR).
    static let messageAddress = MemoryMap.gicMessageFrame + UInt64(HV_GIC_REG_GICM_SET_SPI_NSR.rawValue)

    // Whether the guest enabled the SPI in the distributor's GICD_ISENABLER<n>.
    static func isEnabled(_ interrupt: UInt32) -> Bool {
        let register = hv_gic_distributor_reg_t(
            rawValue: HV_GIC_DISTRIBUTOR_REG_GICD_ISENABLER0.rawValue + UInt16(interrupt / 32 * 4))
        var value: UInt64 = 0
        return hv_gic_get_distributor_reg(register, &value) == HV_SUCCESS && value & 1 << (interrupt % 32) != 0
    }
}

// MARK: - Saving and restoring (ADR-0064)

extension InterruptController {
    // This host's GIC: SGIs and PPIs in each redistributor, SPIs from 32 in the distributor, and the redistributors'
    // region as the device tree and the MADT give it.
    struct Layout: Equatable, Sendable {
        // One past the last SPI.
        var interruptCount: UInt32
        // All of it, as QEMU's virt machine gives its slot: guests walk the frames up to GICR_TYPER.Last.
        var redistributorRegion: RedistributorRegion

        // Registers that hold `perRegister` SPIs each, from INTID 32 on.
        func registers(holding perRegister: UInt32) -> Range<UInt32> {
            32 / perRegister..<(interruptCount + perRegister - 1) / perRegister
        }
    }

    struct RedistributorRegion: Codable, Equatable, Sendable, CustomStringConvertible {
        var base: UInt64
        var size: UInt64

        var description: String {
            "\(binarySize(size)) at 0x\(String(base, radix: 16))"
        }
    }

    // The GIC, taken both ways: Hypervisor.framework's own data, which leaves out the CPU interfaces, and the
    // distributor's and redistributors' registers, which restore it when the framework refuses its data.
    struct SavedState: Codable, Equatable, Sendable {
        var data: Data?
        var distributor: Distributor
        // By vCPU.
        var redistributors: [Redistributor]
        // Where the guest was told the redistributors are, which a restore does not move.
        var redistributorRegion: RedistributorRegion

        func problems(on layout: Layout, cpuCount: Int) -> [String] {
            var problems: [String] = []
            if redistributorRegion != layout.redistributorRegion {
                problems.append(
                    "its GIC's redistributor region is \(redistributorRegion), and the machine's "
                        + "\(layout.redistributorRegion)")
            }
            let counts = [
                (distributor.groups.count, 32), (distributor.enabled.count, 32), (distributor.pending.count, 32),
                (distributor.active.count, 32), (distributor.priorities.count, 4),
                (distributor.configurations.count, 16),
                (distributor.routes.count, 1),
            ]
            if counts.contains(where: { $0.0 != layout.registers(holding: UInt32($0.1)).count }) {
                problems.append("its GIC has other interrupts than this host's, which has \(layout.interruptCount)")
            }
            if redistributors.count != cpuCount {
                problems.append("its GIC has \(redistributors.count) redistributors for \(cpuCount) vCPUs")
            }
            if redistributors.contains(where: { $0.priorities.count != 8 || $0.configurations.count != 2 }) {
                problems.append("a redistributor's registers are missing")
            }
            return problems
        }
    }

    // The SPIs' registers, one array per kind, from the register that holds INTID 32.
    struct Distributor: Codable, Equatable, Sendable {
        var control: UInt64
        var groups: [UInt64]
        var enabled: [UInt64]
        var pending: [UInt64]
        var active: [UInt64]
        var priorities: [UInt64]
        var configurations: [UInt64]
        var routes: [UInt64]
    }

    // One vCPU's SGIs and PPIs.
    struct Redistributor: Codable, Equatable, Sendable {
        var group: UInt64
        var enabled: UInt64
        var pending: UInt64
        var active: UInt64
        var priorities: [UInt64]
        var configurations: [UInt64]
    }

    enum RestorePath: String, Codable, Sendable {
        case data
        case registers
    }

    // GICv3 offsets (ARM IHI 0069), which Hypervisor.framework's register enumerations equal.
    private enum Offset {
        static let control: UInt32 = 0x0000
        static let groups: UInt32 = 0x0080
        static let setEnabled: UInt32 = 0x0100
        static let clearEnabled: UInt32 = 0x0180
        static let setPending: UInt32 = 0x0200
        static let clearPending: UInt32 = 0x0280
        static let setActive: UInt32 = 0x0300
        static let clearActive: UInt32 = 0x0380
        static let priorities: UInt32 = 0x0400
        static let configurations: UInt32 = 0x0C00
        static let routes: UInt32 = 0x6000
        // A redistributor's SGI and PPI registers are in its second frame.
        static let interruptFrame: UInt32 = 0x1_0000
    }

    // Nil when the framework cannot represent the state, which the header allows. The machine must be held.
    func capturedData() throws -> Data? {
        let state = hv_gic_state_create()
        // hv_gic_state_create is annotated non-null, yet "returns no object" when it cannot represent the state.
        guard unsafeBitCast(state, to: OpaquePointer?.self) != nil else { return nil }
        var size = 0
        try check(hv_gic_state_get_size(state, &size), "hv_gic_state_get_size")
        var data = Data(count: size)
        try data.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            try check(hv_gic_state_get_data(state, base), "hv_gic_state_get_data")
        }
        return data
    }

    // Hypervisor.framework's result: it refuses data that a software update made incompatible.
    func restore(data: Data) -> hv_return_t {
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return hv_return_t(truncatingIfNeeded: HV_BAD_ARGUMENT) }
            return hv_gic_set_state(base, bytes.count)
        }
    }

    func capturedDistributor() throws -> Distributor {
        func read(_ base: UInt32, holding perRegister: UInt32, width: UInt32 = 4) throws -> [UInt64] {
            try layout.registers(holding: perRegister).map { try Self.distributorRegister(base + $0 * width) }
        }
        return Distributor(
            control: try Self.distributorRegister(Offset.control), groups: try read(Offset.groups, holding: 32),
            enabled: try read(Offset.setEnabled, holding: 32), pending: try read(Offset.setPending, holding: 32),
            active: try read(Offset.setActive, holding: 32), priorities: try read(Offset.priorities, holding: 4),
            configurations: try read(Offset.configurations, holding: 16),
            routes: try read(Offset.routes, holding: 1, width: 8))
    }

    // The first step of the registers' restore, before any redistributor's (QEMU's hvf GIC does the same).
    func restoreControl(_ distributor: Distributor) throws {
        try Self.setDistributorRegister(Offset.control, distributor.control)
    }

    // Each interrupt is configured and routed while disabled, as GICv3 leaves a change to an enabled one unpredictable,
    // and its target and configuration come before its pending state, as in QEMU's hvf GIC.
    func restoreDistributor(_ distributor: Distributor) throws {
        func write(_ base: UInt32, holding perRegister: UInt32, width: UInt32 = 4, _ values: [UInt64]) throws {
            for (number, value) in zip(layout.registers(holding: perRegister), values) {
                try Self.setDistributorRegister(base + number * width, value)
            }
        }
        let allSet = [UInt64](repeating: 0xFFFF_FFFF, count: distributor.enabled.count)
        try write(Offset.clearEnabled, holding: 32, allSet)
        try write(Offset.groups, holding: 32, distributor.groups)
        try write(Offset.routes, holding: 1, width: 8, distributor.routes)
        try write(Offset.configurations, holding: 16, distributor.configurations)
        try write(Offset.priorities, holding: 4, distributor.priorities)
        try write(Offset.clearPending, holding: 32, allSet)
        try write(Offset.setPending, holding: 32, distributor.pending)
        try write(Offset.clearActive, holding: 32, allSet)
        try write(Offset.setActive, holding: 32, distributor.active)
        try write(Offset.setEnabled, holding: 32, distributor.enabled)
    }

    // On the vCPU's own thread.
    static func capturedRedistributor(of cpu: hv_vcpu_t) throws -> Redistributor {
        func read(_ offset: UInt32) throws -> UInt64 {
            try redistributorRegister(Offset.interruptFrame + offset, of: cpu)
        }
        return Redistributor(
            group: try read(Offset.groups), enabled: try read(Offset.setEnabled), pending: try read(Offset.setPending),
            active: try read(Offset.setActive), priorities: try (0..<8).map { try read(Offset.priorities + $0 * 4) },
            configurations: try (0..<2).map { try read(Offset.configurations + $0 * 4) })
    }

    // On the vCPU's own thread, after the distributor's control and before its other registers.
    static func restoreRedistributor(_ redistributor: Redistributor, of cpu: hv_vcpu_t) throws {
        func write(_ offset: UInt32, _ value: UInt64) throws {
            try setRedistributorRegister(Offset.interruptFrame + offset, value, of: cpu)
        }
        try write(Offset.clearEnabled, 0xFFFF_FFFF)
        try write(Offset.groups, redistributor.group)
        for (number, value) in redistributor.configurations.enumerated() {
            try write(Offset.configurations + UInt32(number) * 4, value)
        }
        for (number, value) in redistributor.priorities.enumerated() {
            try write(Offset.priorities + UInt32(number) * 4, value)
        }
        try write(Offset.clearPending, 0xFFFF_FFFF)
        try write(Offset.setPending, redistributor.pending)
        try write(Offset.clearActive, 0xFFFF_FFFF)
        try write(Offset.setActive, redistributor.active)
        try write(Offset.setEnabled, redistributor.enabled)
    }

    private static func distributorRegister(_ offset: UInt32) throws -> UInt64 {
        var value: UInt64 = 0
        try check(
            hv_gic_get_distributor_reg(hv_gic_distributor_reg_t(rawValue: UInt16(offset)), &value),
            "hv_gic_get_distributor_reg(GICD+\(hex(offset)))")
        return value
    }

    private static func setDistributorRegister(_ offset: UInt32, _ value: UInt64) throws {
        try check(
            hv_gic_set_distributor_reg(hv_gic_distributor_reg_t(rawValue: UInt16(offset)), value),
            "hv_gic_set_distributor_reg(GICD+\(hex(offset)))")
    }

    private static func redistributorRegister(_ offset: UInt32, of cpu: hv_vcpu_t) throws -> UInt64 {
        var value: UInt64 = 0
        try check(
            hv_gic_get_redistributor_reg(cpu, hv_gic_redistributor_reg_t(rawValue: offset), &value),
            "hv_gic_get_redistributor_reg(GICR+\(hex(offset)))")
        return value
    }

    private static func setRedistributorRegister(_ offset: UInt32, _ value: UInt64, of cpu: hv_vcpu_t) throws {
        try check(
            hv_gic_set_redistributor_reg(cpu, hv_gic_redistributor_reg_t(rawValue: offset), value),
            "hv_gic_set_redistributor_reg(GICR+\(hex(offset)))")
    }

    private static func hex(_ offset: UInt32) -> String {
        "0x" + String(offset, radix: 16)
    }
}
