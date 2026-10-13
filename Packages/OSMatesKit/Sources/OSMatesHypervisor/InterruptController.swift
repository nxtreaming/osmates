import Hypervisor

// The GICv3 that Hypervisor.framework provides in the kernel, placed where QEMU's virt machine has it.
struct InterruptController {
    let distributorSize: UInt64
    let redistributorSize: UInt64
    let firstSPI: UInt32
    let messageFrameSize: UInt64
    // The SPIs that message-signaled interrupts raise, above the ones wired to devices.
    let messageInterrupts: Range<UInt32>

    init(cpuCount: Int) throws {
        var distributorSize = 0
        var redistributorSize = 0
        var distributorAlignment = 0
        var redistributorAlignment = 0
        try check(hv_gic_get_distributor_size(&distributorSize), "hv_gic_get_distributor_size")
        try check(hv_gic_get_redistributor_size(&redistributorSize), "hv_gic_get_redistributor_size")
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
            MemoryMap.gicRedistributors + UInt64(redistributorSize * cpuCount) <= MemoryMap.uart,
            MemoryMap.gicMessageFrame % UInt64(messageFrameAlignment) == 0,
            MemoryMap.gicMessageFrame + UInt64(messageFrameSize) <= MemoryMap.gicRedistributors,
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
        self.redistributorSize = UInt64(redistributorSize * cpuCount)
        self.firstSPI = firstSPI
        self.messageFrameSize = UInt64(messageFrameSize)
        self.messageInterrupts = messageInterrupts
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
