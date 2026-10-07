// The device tree the firmware reads, in the shape QEMU's virt machine gives.
struct MachineDescription {
    let cpuCount: Int
    let memorySize: UInt64
    let interruptController: InterruptController

    private static let gicHandle: UInt32 = 1
    private static let clockHandle: UInt32 = 2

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
            let cpu = cpus.child("cpu@\(index)")
            cpu.set("device_type", string: "cpu")
            cpu.set("compatible", string: "arm,arm-v8")
            cpu.set("reg", cells: [UInt32(index)])
            cpu.set("enable-method", string: "psci")
        }

        let psci = root.child("psci")
        psci.set("compatible", strings: ["arm,psci-1.0", "arm,psci-0.2"])
        psci.set("method", string: "hvc")

        let gic = root.child("intc@8000000")
        gic.set("compatible", string: "arm,gic-v3")
        gic.set("#interrupt-cells", cells: [3])
        gic.set("interrupt-controller")
        gic.set(
            "reg",
            regions: [
                (MemoryMap.gicDistributor, interruptController.distributorSize),
                (MemoryMap.gicRedistributors, interruptController.redistributorSize),
            ])
        gic.set("#redistributor-regions", cells: [1])
        gic.set("phandle", cells: [Self.gicHandle])

        // Private interrupts of the secure, non-secure, virtual and hypervisor timers, level triggered.
        let timer = root.child("timer")
        timer.set("compatible", string: "arm,armv8-timer")
        timer.set("interrupts", cells: [1, 13, 4, 1, 14, 4, 1, 11, 4, 1, 10, 4])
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

        let flash = root.child("flash@0")
        flash.set("compatible", string: "cfi-flash")
        flash.set(
            "reg",
            regions: [(MemoryMap.codeFlash, MemoryMap.flashSize), (MemoryMap.variablesFlash, MemoryMap.flashSize)])
        flash.set("bank-width", cells: [4])
        return root
    }
}
