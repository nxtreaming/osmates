import Hypervisor

// The GICv3 that Hypervisor.framework provides in the kernel, placed where QEMU's virt machine has it.
struct InterruptController {
    let distributorSize: UInt64
    let redistributorSize: UInt64
    let firstSPI: UInt32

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
        guard MemoryMap.gicDistributor % UInt64(distributorAlignment) == 0,
            MemoryMap.gicRedistributors % UInt64(redistributorAlignment) == 0,
            MemoryMap.gicRedistributors + UInt64(redistributorSize * cpuCount) <= MemoryMap.uart
        else { throw HypervisorError.unsupported("this host's interrupt controller layout") }

        let configuration = hv_gic_config_create()
        try check(
            hv_gic_config_set_distributor_base(configuration, MemoryMap.gicDistributor),
            "hv_gic_config_set_distributor_base")
        try check(
            hv_gic_config_set_redistributor_base(configuration, MemoryMap.gicRedistributors),
            "hv_gic_config_set_redistributor_base")
        try check(hv_gic_create(configuration), "hv_gic_create")

        var firstSPI: UInt32 = 0
        var count: UInt32 = 0
        try check(hv_gic_get_spi_interrupt_range(&firstSPI, &count), "hv_gic_get_spi_interrupt_range")
        self.distributorSize = UInt64(distributorSize)
        self.redistributorSize = UInt64(redistributorSize * cpuCount)
        self.firstSPI = firstSPI
    }
}
