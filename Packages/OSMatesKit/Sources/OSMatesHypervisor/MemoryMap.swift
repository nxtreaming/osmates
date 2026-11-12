import OSMatesGPU

// The layout of QEMU's virt machine, which EDK2's ArmVirtQemu firmware and later virtio-win expect (ADR-0018).
enum MemoryMap {
    static let codeFlash: UInt64 = 0x0000_0000
    static let variablesFlash: UInt64 = 0x0400_0000
    static let flashSize: UInt64 = 0x0400_0000
    static let gicDistributor: UInt64 = 0x0800_0000
    // The GICv2m-style frame that message-signaled interrupts write to, where QEMU's virt machine has its v2m.
    static let gicMessageFrame: UInt64 = 0x0802_0000
    static let uart: UInt64 = 0x0900_0000
    static let rtc: UInt64 = 0x0901_0000
    static let firmwareConfiguration: UInt64 = 0x0902_0000
    // Where QEMU's virt machine has its generic event device's event selector.
    static let genericEvents: UInt64 = 0x0908_0000
    // The battery's and the AC adapter's registers, on a page QEMU's virt machine leaves free.
    static let powerSupply: UInt64 = 0x090D_0000
    // QEMU's virtio-mmio slot, unused here: the region outgrows QEMU's redistributor slot (ADR-0018).
    static let gicRedistributors: UInt64 = 0x0A00_0000
    static let gicRedistributorRoom = tpm - gicRedistributors
    // Where QEMU's virt machine has its platform bus, on which it puts a TPM.
    static let tpm: UInt64 = 0x0C00_0000
    // The FIFO's five localities; a CRB has the first page (ADR-0105).
    static let tpmSize: UInt64 = 0x5000
    // The TPM's physical presence interface, which QEMU's virt machine puts after the FIFO's registers.
    static let tpmPhysicalPresence: UInt64 = 0x0C00_5000
    static let tpmPhysicalPresenceSize: UInt64 = 0x400
    static let pciMemory: UInt64 = 0x1000_0000
    static let pciMemorySize: UInt64 = 0x2EFF_0000
    static let pciIO: UInt64 = 0x3EFF_0000
    static let pciIOSize: UInt64 = 0x1_0000
    // 16 buses of enhanced configuration space.
    static let pciConfiguration: UInt64 = 0x3F00_0000
    static let pciConfigurationSize: UInt64 = 0x0100_0000
    static let pciBusCount = pciConfigurationSize >> 20
    static let deviceSize: UInt64 = 0x1000
    static let ram: UInt64 = 0x4000_0000
    // The accelerated GPU's host-visible BAR and the 64-bit BARs the firmware puts beside it once there is room above
    // 4 GiB (ADR-0193).
    static let highPCIMemorySize = 2 * GPULimits.hostVisibleSize

    // The 64-bit PCI window of a machine with the accelerated GPU: after its RAM, aligned to its size, as QEMU's virt
    // machine places its high regions.
    static func highPCIMemory(memorySize: UInt64) -> Range<UInt64> {
        let top = ram + memorySize
        let base = (top + highPCIMemorySize - 1) / highPCIMemorySize * highPCIMemorySize
        return base..<base + highPCIMemorySize
    }

    // Shared peripheral interrupts, numbered from the first SPI as the device tree counts them.
    static let uartInterrupt: UInt32 = 1
    static let rtcInterrupt: UInt32 = 2
    // Where QEMU's virt machine has its generic event device's.
    static let genericEventInterrupt: UInt32 = 9
    // The first QEMU's virt machine leaves free; its platform bus's interrupts start past the 64 wired here.
    static let tpmInterrupt: UInt32 = 10
}
