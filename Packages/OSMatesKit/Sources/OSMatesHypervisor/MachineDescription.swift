import Hypervisor

// The device tree the firmware reads, in the shape QEMU's virt machine gives.
struct MachineDescription {
    let cpuCount: Int
    let memorySize: UInt64
    let distributorSize: UInt64
    let redistributorRegion: InterruptController.RedistributorRegion
    let messageFrameSize: UInt64
    let messageInterrupts: Range<UInt32>
    let tpm: TPMInterfaceKind?
    // The 64-bit PCI window of a machine with the accelerated GPU (ADR-0193).
    let highPCIMemory: Range<UInt64>?
    // A machine whose vCPUs start at EL2 (ADR-0205).
    let el2: GuestEL2?

    init(
        cpuCount: Int, memorySize: UInt64, interruptController: InterruptController, tpm: TPMInterfaceKind?,
        highPCIMemory: Range<UInt64>? = nil, el2: GuestEL2? = nil
    ) {
        self.init(
            cpuCount: cpuCount, memorySize: memorySize, distributorSize: interruptController.distributorSize,
            redistributorRegion: interruptController.layout.redistributorRegion,
            messageFrameSize: interruptController.messageFrameSize,
            messageInterrupts: interruptController.messageInterrupts, tpm: tpm, highPCIMemory: highPCIMemory, el2: el2)
    }

    init(
        cpuCount: Int, memorySize: UInt64, distributorSize: UInt64,
        redistributorRegion: InterruptController.RedistributorRegion, messageFrameSize: UInt64,
        messageInterrupts: Range<UInt32>, tpm: TPMInterfaceKind?, highPCIMemory: Range<UInt64>? = nil,
        el2: GuestEL2? = nil
    ) {
        self.el2 = el2
        self.highPCIMemory = highPCIMemory
        self.cpuCount = cpuCount
        self.memorySize = memorySize
        self.distributorSize = distributorSize
        self.redistributorRegion = redistributorRegion
        self.messageFrameSize = messageFrameSize
        self.messageInterrupts = messageInterrupts
        self.tpm = tpm
    }

    private static let gicHandle: UInt32 = 1
    private static let clockHandle: UInt32 = 2
    private static let messageFrameHandle: UInt32 = 3

    func deviceTree() -> DeviceTreeNode {
        let root = DeviceTreeNode("")
        root.set("#address-cells", cells: [2])
        root.set("#size-cells", cells: [2])
        root.set("compatible", string: "linux,dummy-virt")
        root.set("interrupt-parent", cells: [Self.gicHandle])

        root.child("chosen").set("stdout-path", string: "/pl011@9000000")

        let memory = root.child("memory@40000000")
        memory.set("device_type", string: "memory")
        memory.set("reg", regions: [(MemoryMap.ram, memorySize)])

        let cpus = root.child("cpus")
        cpus.set("#address-cells", cells: [1])
        cpus.set("#size-cells", cells: [0])
        for index in 0..<cpuCount {
            let affinity = VirtualCPU.affinity(ofIndex: index)
            let cpu = cpus.child("cpu@\(String(affinity, radix: 16))")
            cpu.set("device_type", string: "cpu")
            cpu.set("compatible", string: "arm,arm-v8")
            cpu.set("reg", cells: [UInt32(affinity)])
            cpu.set("enable-method", string: "psci")
        }

        let pmu = root.child("pmu")
        pmu.set("compatible", string: "arm,armv8-pmuv3")
        pmu.set("interrupts", cells: [1, UInt32(HV_GIC_INT_PERFORMANCE_MONITOR.rawValue) - 16, 4])

        let psci = root.child("psci")
        psci.set("compatible", strings: ["arm,psci-1.0", "arm,psci-0.2"])
        psci.set("method", string: el2 == nil ? "hvc" : GuestEL2.psciMethod)

        let gic = root.child("intc@8000000")
        gic.set("compatible", string: "arm,gic-v3")
        gic.set("#interrupt-cells", cells: [3])
        gic.set("interrupt-controller")
        gic.set(
            "reg",
            regions: [
                (MemoryMap.gicDistributor, distributorSize),
                (redistributorRegion.base, redistributorRegion.size),
            ])
        gic.set("#redistributor-regions", cells: [1])
        gic.set("#address-cells", cells: [2])
        gic.set("#size-cells", cells: [2])
        gic.set("ranges")
        gic.set("phandle", cells: [Self.gicHandle])
        // The maintenance interrupt, a level-triggered PPI, which a guest hypervisor's virtual GIC needs.
        if let el2 {
            gic.set("interrupts", cells: [1, el2.maintenanceInterrupt - 16, 4])
        }

        let messageFrame = gic.child("v2m@8020000")
        messageFrame.set("compatible", string: "arm,gic-v2m-frame")
        messageFrame.set("msi-controller")
        messageFrame.set("reg", regions: [(MemoryMap.gicMessageFrame, messageFrameSize)])
        messageFrame.set("arm,msi-base-spi", cells: [messageInterrupts.lowerBound])
        messageFrame.set("arm,msi-num-spis", cells: [UInt32(messageInterrupts.count)])
        messageFrame.set("phandle", cells: [Self.messageFrameHandle])

        // Private interrupts of the secure, non-secure, virtual and hypervisor timers, level triggered.
        let timer = root.child("timer")
        timer.set("compatible", string: "arm,armv8-timer")
        let hypervisorTimer = (el2?.physicalTimerInterrupt).map { $0 - 16 } ?? 10
        timer.set("interrupts", cells: [1, 13, 4, 1, 14, 4, 1, 11, 4, 1, hypervisorTimer, 4])
        timer.set("always-on")

        let clock = root.child("apb-pclk")
        clock.set("compatible", string: "fixed-clock")
        clock.set("#clock-cells", cells: [0])
        clock.set("clock-frequency", cells: [24_000_000])
        clock.set("clock-output-names", string: "clk24mhz")
        clock.set("phandle", cells: [Self.clockHandle])

        let uart = root.child("pl011@9000000")
        uart.set("compatible", strings: ["arm,pl011", "arm,primecell"])
        uart.set("reg", regions: [(MemoryMap.uart, MemoryMap.deviceSize)])
        uart.set("interrupts", cells: [0, MemoryMap.uartInterrupt, 4])
        uart.set("clocks", cells: [Self.clockHandle, Self.clockHandle])
        uart.set("clock-names", strings: ["uartclk", "apb_pclk"])

        let rtc = root.child("pl031@9010000")
        rtc.set("compatible", strings: ["arm,pl031", "arm,primecell"])
        rtc.set("reg", regions: [(MemoryMap.rtc, MemoryMap.deviceSize)])
        rtc.set("interrupts", cells: [0, MemoryMap.rtcInterrupt, 4])
        rtc.set("clocks", cells: [Self.clockHandle])
        rtc.set("clock-names", string: "apb_pclk")

        let configuration = root.child("fw-cfg@9020000")
        configuration.set("compatible", string: "qemu,fw-cfg-mmio")
        configuration.set("reg", regions: [(MemoryMap.firmwareConfiguration, 0x18)])
        configuration.set("dma-coherent")

        // Legacy PCI interrupts: pin p of a device in slot s raises GIC line 3 + (s + p - 1) % 4.
        let pci = root.child("pcie@10000000")
        pci.set("compatible", string: "pci-host-ecam-generic")
        pci.set("device_type", string: "pci")
        pci.set("reg", regions: [(MemoryMap.pciConfiguration, MemoryMap.pciConfigurationSize)])
        pci.set("bus-range", cells: [0, UInt32(MemoryMap.pciBusCount) - 1])
        pci.set("#address-cells", cells: [3])
        pci.set("#size-cells", cells: [2])
        // A 64-bit window is 0x0300_0000, without the prefetchable bit, which EDK2's FdtPciHostBridgeLib reads as
        // another type; it puts every 64-bit BAR there, the accelerated GPU's host-visible one among them.
        let high = highPCIMemory.map { window -> [UInt32] in
            let (base, size) = (window.lowerBound, UInt64(window.count))
            let address = [UInt32(base >> 32), UInt32(truncatingIfNeeded: base)]
            return [0x0300_0000] + address + address + [UInt32(size >> 32), UInt32(truncatingIfNeeded: size)]
        }
        pci.set(
            "ranges",
            cells: [
                0x0100_0000, 0, 0, 0, UInt32(MemoryMap.pciIO), 0, UInt32(MemoryMap.pciIOSize),
                0x0200_0000, 0, UInt32(MemoryMap.pciMemory), 0, UInt32(MemoryMap.pciMemory), 0,
                UInt32(MemoryMap.pciMemorySize),
            ] + (high ?? []))
        pci.set("dma-coherent")
        pci.set("msi-parent", cells: [Self.messageFrameHandle])
        pci.set("linux,pci-domain", cells: [0])
        pci.set("#interrupt-cells", cells: [1])
        pci.set("interrupt-map-mask", cells: [0x1800, 0, 0, 7])
        pci.set(
            "interrupt-map",
            cells: (0..<4).flatMap { slot in
                (1...4).flatMap { pin -> [UInt32] in
                    [
                        UInt32(slot) << 11, 0, 0, UInt32(pin), Self.gicHandle, 0, 0, 0,
                        PCIInterrupts.first + UInt32((slot + pin - 1) % 4), 4,
                    ]
                }
            })

        // EDK2's ArmVirtQemu finds a TPM by this binding alone and reads its interface from the TPM; the OS gets ACPI
        // (ADR-0105).
        if let tpm {
            let node = root.child("tpm@c000000")
            node.set("compatible", string: "tcg,tpm-tis-mmio")
            node.set("reg", regions: [(MemoryMap.tpm, tpm.size)])
            node.set("interrupts", cells: [0, MemoryMap.tpmInterrupt, 4])
        }

        let flash = root.child("flash@0")
        flash.set("compatible", string: "cfi-flash")
        flash.set(
            "reg",
            regions: [(MemoryMap.codeFlash, MemoryMap.flashSize), (MemoryMap.variablesFlash, MemoryMap.flashSize)])
        flash.set("bank-width", cells: [4])
        return root
    }
}
