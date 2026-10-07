// The layout of QEMU's virt machine, which EDK2's ArmVirtQemu firmware and later virtio-win expect (ADR-0018).
enum MemoryMap {
    static let codeFlash: UInt64 = 0x0000_0000
    static let variablesFlash: UInt64 = 0x0400_0000
    static let flashSize: UInt64 = 0x0400_0000
    static let gicDistributor: UInt64 = 0x0800_0000
    static let gicRedistributors: UInt64 = 0x080A_0000
    static let uart: UInt64 = 0x0900_0000
    static let rtc: UInt64 = 0x0901_0000
    static let deviceSize: UInt64 = 0x1000
    static let ram: UInt64 = 0x4000_0000

    // Shared peripheral interrupts, numbered from the first SPI as the device tree counts them.
    static let uartInterrupt: UInt32 = 1
    static let rtcInterrupt: UInt32 = 2
}
