import Foundation
import Hypervisor

// The ACPI tables of QEMU's virt machine, which EDK2 installs from fw_cfg's table loader (ADR-0021).
struct ACPITables {
    let cpuCount: Int
    let redistributorRegion: InterruptController.RedistributorRegion
    let messageFrameSize: UInt64
    let messageInterrupts: Range<UInt32>
    let tpm: TPMInterfaceKind?
    // From the machine's identity, so that the DSDT depends on the machine alone.
    let batterySerial: String
    // A VM generation counter, for a machine with a generation (ADR-0064).
    let hasGenerationCounter: Bool
    let caches: [ProcessorCache]
    // The 64-bit PCI window of a machine with the accelerated GPU (ADR-0193).
    let highPCIMemory: Range<UInt64>?
    // A machine whose vCPUs start at EL2 (ADR-0205).
    let el2: GuestEL2?

    init(
        cpuCount: Int, caches: [ProcessorCache], interruptController: InterruptController, tpm: TPMInterfaceKind?,
        batterySerial: String, hasGenerationCounter: Bool = false, highPCIMemory: Range<UInt64>? = nil,
        el2: GuestEL2? = nil
    ) {
        self.init(
            cpuCount: cpuCount, caches: caches, redistributorRegion: interruptController.layout.redistributorRegion,
            messageFrameSize: interruptController.messageFrameSize,
            messageInterrupts: interruptController.messageInterrupts, tpm: tpm, batterySerial: batterySerial,
            hasGenerationCounter: hasGenerationCounter, highPCIMemory: highPCIMemory, el2: el2)
    }

    init(
        cpuCount: Int, caches: [ProcessorCache], redistributorRegion: InterruptController.RedistributorRegion,
        messageFrameSize: UInt64, messageInterrupts: Range<UInt32>, tpm: TPMInterfaceKind?, batterySerial: String,
        hasGenerationCounter: Bool = false, highPCIMemory: Range<UInt64>? = nil, el2: GuestEL2? = nil
    ) {
        self.el2 = el2
        self.highPCIMemory = highPCIMemory
        self.cpuCount = cpuCount
        self.caches = caches
        self.redistributorRegion = redistributorRegion
        self.messageFrameSize = messageFrameSize
        self.messageInterrupts = messageInterrupts
        self.tpm = tpm
        self.batterySerial = batterySerial
        self.hasGenerationCounter = hasGenerationCounter
    }

    static let tablesFile = "etc/acpi/tables"
    static let rootPointerFile = "etc/acpi/rsdp"
    static let loaderFile = "etc/table-loader"

    // The GSIs of shared peripheral interrupts start at 32.
    private static func gsi(spi: UInt32) -> UInt32 { 32 + spi }

    func files() -> [FirmwareConfiguration.File] {
        var tables = Data()
        var loader = Loader()
        loader.allocate(Self.tablesFile, alignment: 64, zone: .high)
        loader.allocate(Self.rootPointerFile, alignment: 16, zone: .fSegment)
        if hasGenerationCounter {
            // A page of its own, below 4 GiB as VGIA's pointer is 32 bits (QEMU's vmgenid).
            loader.allocate(GenerationCounter.blobFile, alignment: 4096, zone: .high)
        }

        func add(_ table: Data, pointers: [(offset: Int, size: UInt8, pointee: String)] = []) -> Int {
            while tables.count % 8 != 0 { tables.append(0) }
            let offset = tables.count
            tables.append(table)
            for pointer in pointers {
                loader.addPointer(
                    in: Self.tablesFile, at: offset + pointer.offset, size: pointer.size, to: pointer.pointee)
            }
            loader.addChecksum(in: Self.tablesFile, at: offset + 9, start: offset, length: table.count)
            return offset
        }

        let generationPointer =
            hasGenerationCounter
            ? [(offset: 36 + Self.generationAddressOffset, size: UInt8(4), pointee: GenerationCounter.blobFile)] : []
        let dsdt = add(Self.table("DSDT", revision: 2, differentiatedDefinitions()), pointers: generationPointer)
        if hasGenerationCounter {
            loader.writePointer(
                in: GenerationCounter.addressFile, at: 0, size: 8, to: GenerationCounter.blobFile,
                offset: GenerationCounter.valueOffset)
        }
        let pointer = { (offset: Int) in [(offset: offset, size: UInt8(8), pointee: Self.tablesFile)] }
        var entries = [
            add(fixedDescription(dsdt: dsdt), pointers: pointer(140)),
            add(interruptControllers()),
            add(processorTopology()),
            add(genericTimer()),
            add(pciConfiguration()),
            add(serialConsole()),
            add(debugPort()),
        ]
        if let tpm {
            entries.append(add(trustedPlatformModule(tpm)))
        }
        let xsdt = add(
            Self.table("XSDT", revision: 1, Data(entries.flatMap { AML.bytes(UInt64($0)) })),
            pointers: entries.indices.flatMap { pointer(36 + $0 * 8) })

        var rootPointer = Data("RSD PTR ".utf8)
        rootPointer.append(0)
        rootPointer.append(contentsOf: Array(DeviceIdentifiers.acpiOEM.utf8))
        rootPointer.append(2)
        rootPointer.append(contentsOf: AML.bytes(UInt32(0)) + AML.bytes(UInt32(36)) + AML.bytes(UInt64(xsdt)))
        rootPointer.append(contentsOf: [0, 0, 0, 0])
        loader.addPointer(in: Self.rootPointerFile, at: 24, size: 8, to: Self.tablesFile)
        loader.addChecksum(in: Self.rootPointerFile, at: 8, start: 0, length: 20)
        loader.addChecksum(in: Self.rootPointerFile, at: 32, start: 0, length: 36)

        return [
            FirmwareConfiguration.File(name: Self.tablesFile, data: tables),
            FirmwareConfiguration.File(name: Self.rootPointerFile, data: rootPointer),
            FirmwareConfiguration.File(name: Self.loaderFile, data: loader.commands),
        ]
    }

    // MARK: - Tables

    // The checksum stays 0 here; the loader's ADD_CHECKSUM command sets it once pointers are in place.
    static func table(_ signature: String, revision: UInt8, _ body: Data) -> Data {
        var table = Data(signature.utf8)
        table.append(contentsOf: AML.bytes(UInt32(36 + body.count)))
        table.append(contentsOf: [revision, 0])
        table.append(contentsOf: Array(DeviceIdentifiers.acpiOEM.utf8))
        table.append(contentsOf: Array(DeviceIdentifiers.acpiOEMTable.utf8))
        table.append(contentsOf: AML.bytes(UInt32(1)))
        table.append(contentsOf: Array(DeviceIdentifiers.acpiCreator.utf8))
        table.append(contentsOf: AML.bytes(UInt32(1)))
        table.append(body)
        return table
    }

    // FADT 6.3 of a hardware-reduced platform whose CPUs start through PSCI over HVC, or over SMC with EL2 (5.2.9).
    private func fixedDescription(dsdt: Int) -> Data {
        var body = Data(count: 276 - 36)
        func put<T: FixedWidthInteger>(_ value: T, at offset: Int) {
            body.replaceSubrange(offset - 36..<offset - 36 + MemoryLayout<T>.size, with: AML.bytes(value))
        }
        put(UInt32(1 << 20), at: 112)
        // PSCI_COMPLIANT, and PSCI_USE_HVC without EL2.
        put(UInt16(el2 == nil ? 0b11 : 0b01), at: 129)
        put(UInt8(3), at: 131)
        put(UInt64(dsdt), at: 140)
        return Self.table("FACP", revision: 6, body)
    }

    // MADT: a GIC CPU interface for each CPU, the GICv3 distributor and the redistributors' region (5.2.12).
    private func interruptControllers() -> Data {
        var body = Data(AML.bytes(UInt32(0)) + AML.bytes(UInt32(0)))
        for index in 0..<cpuCount {
            var cpu = Data([0x0B, 80, 0, 0])
            cpu.append(contentsOf: AML.bytes(UInt32(index)) + AML.bytes(UInt32(index)) + AML.bytes(UInt32(1)))
            // No parking protocol; the PMU's level-triggered interrupt.
            cpu.append(contentsOf: AML.bytes(UInt32(0)) + AML.bytes(UInt32(HV_GIC_INT_PERFORMANCE_MONITOR.rawValue)))
            // GICv3 has no GICV or GICH frame to give; the VGIC maintenance interrupt with EL2.
            cpu.append(Data(count: 56 - cpu.count))
            cpu.append(contentsOf: AML.bytes(el2?.maintenanceInterrupt ?? 0))
            cpu.append(Data(count: 68 - cpu.count))
            cpu.append(contentsOf: AML.bytes(UInt64(VirtualCPU.affinity(ofIndex: index))))
            cpu.append(Data(count: 80 - cpu.count))
            body.append(cpu)
        }
        body.append(contentsOf: [0x0C, 24, 0, 0] + AML.bytes(UInt32(0)) + AML.bytes(MemoryMap.gicDistributor))
        body.append(contentsOf: AML.bytes(UInt32(0)) + [3, 0, 0, 0])
        body.append(contentsOf: [0x0E, 16, 0, 0] + AML.bytes(redistributorRegion.base))
        body.append(contentsOf: AML.bytes(UInt32(redistributorRegion.size)))
        // The MSI frame, with its SPIs given here rather than read from GICM_TYPER.
        body.append(contentsOf: [0x0D, 24, 0, 0] + AML.bytes(UInt32(0)) + AML.bytes(MemoryMap.gicMessageFrame))
        body.append(contentsOf: AML.bytes(UInt32(1)) + AML.bytes(UInt16(messageInterrupts.count)))
        body.append(contentsOf: AML.bytes(UInt16(messageInterrupts.lowerBound)))
        return Self.table("APIC", revision: 5, body)
    }

    // PPTT 2 as QEMU's virt machine writes it (5.2.30): one package of identical cores with the shared caches, and a leaf
    // for each vCPU whose ACPI processor ID is its UID in the MADT, with its level 1 caches. The package has no ID, as
    // no processor container device names one. A node names its lowest level's caches, which point at the next level's
    // within the node, as Next Level of Cache is private to the node: Linux takes a cache a leaf links to for the
    // leaf's own.
    private func processorTopology() -> Data {
        let shared = caches.filter(\.isShared)
        let own = caches.filter { !$0.isShared }
        let package = 36
        let lowest = shared.map(\.level).min()
        let named = shared.indices.filter { shared[$0].level == lowest }
        let sharedOffsets = shared.indices.map { package + 20 + 4 * named.count + 24 * $0 }
        var nodes = Self.processor(flags: 0x11, parent: 0, id: 0, resources: named.map { sharedOffsets[$0] })
        for cache in shared {
            nodes += Self.cacheNode(cache, next: Self.nextLevel(after: cache, in: shared, at: sharedOffsets))
        }
        for index in 0..<cpuCount {
            let ownOffsets = own.indices.map { package + nodes.count + 24 * $0 }
            for cache in own {
                nodes += Self.cacheNode(cache, next: 0)
            }
            nodes += Self.processor(flags: 0x0A, parent: package, id: index, resources: ownOffsets)
        }
        return Self.table("PPTT", revision: 2, Data(nodes))
    }

    private static func processor(flags: UInt32, parent: Int, id: Int, resources: [Int]) -> [UInt8] {
        [0, UInt8(20 + 4 * resources.count), 0, 0] + AML.bytes(flags) + AML.bytes(UInt32(parent))
            + AML.bytes(UInt32(id)) + AML.bytes(UInt32(resources.count)) + resources.flatMap { AML.bytes(UInt32($0)) }
    }

    // The next shared level's cache of the same kind, or the unified one, that `cache` is backed by; 0 for the last
    // level.
    private static func nextLevel(after cache: ProcessorCache, in shared: [ProcessorCache], at offsets: [Int]) -> Int {
        let next = shared.indices.first { index in
            shared[index].level == cache.level + 1
                && (shared[index].kind == .unified || cache.kind == .unified || shared[index].kind == cache.kind)
        }
        return next.map { offsets[$0] } ?? 0
    }

    // A cache type structure without the cache ID of revision 3. Size, sets, associativity, allocation, type, write
    // policy for caches that write and line size are valid; an associativity past a byte is left out.
    private static func cacheNode(_ cache: ProcessorCache, next: Int) -> [UInt8] {
        let fitsAssociativity = cache.ways <= UInt8.max
        var flags: UInt32 = 0b0101_1111 | (cache.kind == .instruction ? 0 : 1 << 5)
        if !fitsAssociativity { flags &= ~(1 << 2) }
        // Read allocation for instructions; read and write allocation, write-back, for data.
        let attributes: UInt8 =
            switch cache.kind {
            case .data: 0x02
            case .instruction: 0x04
            case .unified: 0x0A
            }
        return [1, 24, 0, 0] + AML.bytes(flags) + AML.bytes(UInt32(next)) + AML.bytes(cache.size)
            + AML.bytes(cache.sets)
            + [fitsAssociativity ? UInt8(cache.ways) : 0, attributes] + AML.bytes(cache.lineSize)
    }

    // GTDT: the architected timers' private interrupts, level-triggered, active high and always on (5.2.25). The
    // non-secure EL2 timer's is the framework's with EL2.
    private func genericTimer() -> Data {
        var body = Data(AML.bytes(UInt64.max) + AML.bytes(UInt32(0)))
        for interrupt in [29, 30, 27, el2?.physicalTimerInterrupt ?? 26] as [UInt32] {
            body.append(contentsOf: AML.bytes(interrupt) + AML.bytes(UInt32(1 << 2)))
        }
        body.append(contentsOf: AML.bytes(UInt64.max) + AML.bytes(UInt32(0)) + AML.bytes(UInt32(0)))
        return Self.table("GTDT", revision: 2, body)
    }

    // MCFG: the enhanced configuration space of segment 0 (PCI Firmware Specification 3.3, 4.1.2).
    private func pciConfiguration() -> Data {
        var body = Data(count: 8)
        body.append(contentsOf: AML.bytes(MemoryMap.pciConfiguration) + AML.bytes(UInt16(0)))
        body.append(contentsOf: [0, UInt8(MemoryMap.pciBusCount - 1), 0, 0, 0, 0])
        return Self.table("MCFG", revision: 1, body)
    }

    // SPCR 2: the PL011 as the console (Microsoft's Serial Port Console Redirection Table).
    private func serialConsole() -> Data {
        var body = Data([3, 0, 0, 0])
        body.append(contentsOf: [0, 32, 0, 3] + AML.bytes(MemoryMap.uart))
        body.append(contentsOf: [0x08, 0] + AML.bytes(Self.gsi(spi: MemoryMap.uartInterrupt)))
        body.append(contentsOf: [7, 0, 1, 0, 0, 0] + AML.bytes(UInt16.max) + AML.bytes(UInt16.max))
        body.append(contentsOf: [0, 0, 0] + AML.bytes(UInt32(0)) + [0] + AML.bytes(UInt32(0)))
        return Self.table("SPCR", revision: 2, body)
    }

    // DBG2 0 (Microsoft's Debug Port Table 2): one device, the PL011, with its registers as in the SPCR and its device's
    // full path, and no OEM data.
    private func debugPort() -> Data {
        let namespace = Array("\\_SB.COM0".utf8) + [0]
        let (registers, addressSize, name) = (22, 34, 38)
        var device: [UInt8] = [0] + AML.bytes(UInt16(name + namespace.count)) + [1]
        device += AML.bytes(UInt16(namespace.count)) + AML.bytes(UInt16(name)) + AML.bytes(UInt32(0))
        // A serial port, subtype Arm PL011 UART.
        device += AML.bytes(UInt16(0x8000)) + AML.bytes(UInt16(0x0003)) + AML.bytes(UInt16(0))
        device += AML.bytes(UInt16(registers)) + AML.bytes(UInt16(addressSize))
        device += [0, 32, 0, 3] + AML.bytes(MemoryMap.uart) + AML.bytes(UInt32(MemoryMap.deviceSize)) + namespace
        return Self.table("DBG2", revision: 0, Data(AML.bytes(UInt32(44)) + AML.bytes(UInt32(1)) + device))
    }

    // TPM2 4 of a client TPM: start method 6 for the FIFO, 7 for a CRB started through its Start register (TCG ACPI
    // Specification 1.3, 8.3).
    private func trustedPlatformModule(_ tpm: TPMInterfaceKind) -> Data {
        var body = Data(AML.bytes(UInt16(0)) + AML.bytes(UInt16(0)) + AML.bytes(tpm.controlArea))
        body.append(contentsOf: AML.bytes(tpm.startMethod))
        body.append(Data(count: 12))
        return Self.table("TPM2", revision: 4, body)
    }

    // MARK: - DSDT

    private func differentiatedDefinitions() -> Data {
        let processors = (0..<cpuCount).map { index in
            AML.device(
                String(format: "C%03X", index), AML.declare("_HID", AML.string("ACPI0007")),
                AML.declare("_UID", AML.integer(UInt64(index))))
        }
        let console = AML.device(
            "COM0", AML.declare("_HID", AML.string("ARMH0011")), AML.declare("_UID", AML.integer(0)),
            AML.declare(
                "_CRS",
                AML.resources(
                    ResourceDescriptor.memory32Fixed(base: MemoryMap.uart, length: MemoryMap.deviceSize),
                    ResourceDescriptor.interrupt(Self.gsi(spi: MemoryMap.uartInterrupt)))))
        // Interrupt links make the SPIs level-triggered and active high; legacy PCI interrupts default to active low.
        let links = (0..<4).map { pin in
            let interrupt = AML.resources(
                ResourceDescriptor.interrupt(Self.gsi(spi: PCIInterrupts.first + UInt32(pin))))
            return AML.device(
                Self.link(pin), AML.declare("_HID", AML.eisaID("PNP0C0F")),
                AML.declare("_UID", AML.integer(UInt64(pin))),
                AML.declare("_PRS", interrupt), AML.declare("_CRS", interrupt), AML.method("_SRS", arguments: 1))
        }
        let tpm =
            self.tpm.map { kind in
                AML.device(
                    "TPM0", AML.declare("_HID", AML.string("MSFT0101")),
                    AML.declare("_STR", AML.string("TPM 2.0 Device")), AML.declare("_UID", AML.integer(0)),
                    AML.declare("_STA", AML.integer(0x0F)),
                    AML.declare(
                        "_CRS",
                        AML.resources(
                            ResourceDescriptor.memory32Fixed(base: MemoryMap.tpm, length: kind.size),
                            ResourceDescriptor.interrupt(Self.gsi(spi: MemoryMap.tpmInterrupt)))),
                    Self.physicalPresence(base: MemoryMap.tpmPhysicalPresence))
            } ?? []
        let body = AML.scope(
            "\\_SB",
            processors.flatMap { $0 } + console + links.flatMap { $0 } + pciRoot() + tpm + genericEvents()
                + powerSupply() + battery() + adapter() + (hasGenerationCounter ? generationCounter() : []))
        let address = hasGenerationCounter ? AML.declare("VGIA", AML.dword(0)) : []
        return Data(address + body)
    }

    // VGIA's DWord, first in the DSDT's body: a NameOp, its name and the DWord prefix come before it.
    static let generationAddressOffset = 6

    // Microsoft's VM generation counter (Virtual Machine Generation ID, 2012), as QEMU's: `_HID` the vendor's own,
    // `_CID` and `_DDN` `VM_Gen_Counter`, and `ADDR` the value's address, low and high Dwords, in a package filled
    // in place, as Windows mishandles one a method builds. Absent until the loader patched VGIA.
    private func generationCounter() -> [UInt8] {
        let address = AML.name("\\VGIA")
        return AML.device(
            "VGEN", AML.declare("_HID", AML.string(DeviceIdentifiers.generationCounter)),
            AML.declare("_CID", AML.string("VM_Gen_Counter")), AML.declare("_DDN", AML.string("VM_Gen_Counter")),
            AML.method(
                "_STA", arguments: 0, AML.if(AML.equal(address, AML.integer(0)), AML.return(AML.integer(0))),
                AML.return(AML.integer(0x0F))),
            AML.declare("VADR", AML.package([AML.integer(0), AML.integer(0)])),
            AML.method(
                "ADDR", arguments: 0, serialized: true,
                AML.add(
                    address, AML.integer(UInt64(GenerationCounter.valueOffset)),
                    into: AML.index(AML.name("VADR"), AML.integer(0))),
                AML.return(AML.name("VADR"))))
    }

    // A control method power button (9.5), and the battery and the AC adapter, notified through a generic event
    // device (5.6.9) whose one interrupt has `_EVT` read QEMU's event selector, as on QEMU's virt machine.
    private func genericEvents() -> [UInt8] {
        let button = AML.device(
            "PWRB", AML.declare("_HID", AML.eisaID("PNP0C0C")), AML.declare("_UID", AML.integer(0)))
        let selector = AML.local(0)
        func notify(_ device: String, _ value: UInt64, on event: GenericEventDevice.Events) -> [UInt8] {
            let bits = AML.integer(UInt64(event.rawValue))
            return AML.if(
                AML.equal(AML.and(selector, bits, into: AML.nullName), bits),
                AML.notify(AML.name(device), AML.integer(value)))
        }
        let events = AML.device(
            "GED", AML.declare("_HID", AML.string("ACPI0013")), AML.declare("_UID", AML.integer(0)),
            AML.declare(
                "_CRS",
                AML.resources(
                    ResourceDescriptor.interrupt(Self.gsi(spi: MemoryMap.genericEventInterrupt), edgeTriggered: true))),
            AML.operationRegion("EREG", systemMemory: MemoryMap.genericEvents, length: 4),
            AML.field("EREG", update: .writeAsZeros, ["ESEL"]),
            AML.method(
                "_EVT", arguments: 1, serialized: true, AML.store(AML.name("ESEL"), into: selector),
                notify("\\_SB.PWRB", 0x80, on: .powerButton), notify("\\_SB.BAT0", 0x81, on: .batteryInformation),
                notify("\\_SB.BAT0", 0x80, on: .batteryStatus), notify("\\_SB.ADP0", 0x80, on: .adapter),
                hasGenerationCounter ? notify("\\_SB.VGEN", 0x80, on: .generation) : []))
        return button + events
    }

    // The registers of `PowerSupply`, which both devices read.
    private func powerSupply() -> [UInt8] {
        let names = PowerSupply.registerNames
        return AML.operationRegion("PSUP", systemMemory: MemoryMap.powerSupply, length: UInt64(4 * names.count))
            + AML.field("PSUP", update: .preserve, names)
    }

    // A control method battery (10.2), as Microsoft's battery guidance for Windows asks but for the departures of
    // ADR-0050; absent while `_STA` is 0.
    private func battery() -> [UInt8] {
        // `_BIX` revision 0, in mW and mWh: rechargeable, the cycle count, sampling times and averaging intervals
        // unknown, an accuracy of 95%, and granularities of 1% and 0.25%.
        let numbers: [UInt32] = [
            0, 0, PowerSupply.designCapacity, PowerSupply.designCapacity, 1, PowerSupply.designVoltage,
            PowerSupply.warningCapacity, PowerSupply.lowCapacity, PowerSupply.unknown, 95_000, PowerSupply.unknown,
            PowerSupply.unknown, PowerSupply.unknown, PowerSupply.unknown, PowerSupply.designCapacity / 100,
            PowerSupply.designCapacity / 400,
        ]
        let strings = ["OSMates Virtual Battery", batterySerial, "LION", "OSMates"]
        let information = AML.package(numbers.map { AML.integer(UInt64($0)) } + strings.map(AML.string))
        let status = AML.local(0)
        return AML.device(
            "BAT0", AML.declare("_HID", AML.eisaID("PNP0C0A")), AML.declare("_UID", AML.integer(0)),
            AML.declare("_PCL", AML.package([AML.name("\\_SB")])),
            AML.method(
                "_STA", arguments: 0,
                AML.return(
                    AML.or(
                        AML.name("PSTA"),
                        AML.and(
                            AML.name("BSTA"), AML.integer(UInt64(PowerSupply.Registers.present)), into: AML.nullName),
                        into: AML.nullName))),
            AML.method("_BIX", arguments: 0, AML.return(information)),
            AML.method(
                "_BST", arguments: 0,
                AML.store(
                    AML.package([
                        AML.integer(0), AML.integer(0), AML.integer(0), AML.integer(UInt64(PowerSupply.designVoltage)),
                    ]), into: status),
                AML.and(AML.name("BSTA"), AML.integer(0x07), into: AML.index(status, AML.integer(0))),
                AML.store(AML.name("BRTE"), into: AML.index(status, AML.integer(1))),
                AML.store(AML.name("BCRG"), into: AML.index(status, AML.integer(2))), AML.return(status)),
            AML.method("_BTP", arguments: 1))
    }

    // A power source device (10.3), absent while `_STA` is 0.
    private func adapter() -> [UInt8] {
        AML.device(
            "ADP0", AML.declare("_HID", AML.string("ACPI0003")), AML.declare("_UID", AML.integer(0)),
            AML.declare("_PCL", AML.package([AML.name("\\_SB")])),
            AML.method("_STA", arguments: 0, AML.return(AML.name("PSTA"))),
            AML.method("_PSR", arguments: 0, AML.return(AML.name("PWRS"))))
    }

    // QEMU's tpm_build_ppi_acpi for PPI 1.3 and MOR; without it Windows logs tpm.sys's event 15 (ADR-0051).
    static func physicalPresence(base: UInt64) -> [UInt8] {
        let (zero, one) = (AML.integer(0), AML.integer(1))
        let (uuid, revision, function, arguments) = (AML.argument(0), AML.argument(1), AML.argument(2), AML.argument(3))
        let (operation, flags) = (AML.local(0), AML.local(1))
        let (request, parameter) = (AML.name("PPRQ"), AML.name("PPRM"))
        let (pair, triple) = (AML.name("TPM2"), AML.name("TPM3"))
        // TPM_PPI_FUNC_MASK of the operation's byte, and its values for not implemented and blocked.
        let permission = AML.and(flags, AML.integer(0x07), into: AML.nullName)
        let isNotImplemented = AML.equal(permission, zero)
        let isBlocked = AML.equal(permission, AML.integer(0x02))
        let lookUp =
            AML.store(AML.derefOf(AML.index(arguments, zero)), into: operation)
            + AML.store(AML.call("TPFN", operation), into: flags)
        func when(_ value: UInt64, _ terms: [UInt8]...) -> [UInt8] {
            AML.if(AML.equal(function, AML.integer(value)), terms.flatMap { $0 })
        }
        func whenRevision(_ value: UInt64, _ terms: [UInt8]...) -> [UInt8] {
            AML.if(AML.equal(revision, AML.integer(value)), terms.flatMap { $0 })
        }
        let presence = AML.if(
            AML.equal(uuid, AML.uuid("3DDDFAA6-361B-4EB4-A424-8D10089D1653")),
            when(0, AML.return(AML.buffer([0xFF, 0x01]))),
            when(1, AML.return(AML.string("1.3"))),
            when(
                2, lookUp, AML.if(isNotImplemented, AML.return(one)), AML.store(operation, into: request),
                AML.store(zero, into: parameter), AML.return(zero)),
            when(
                3,
                whenRevision(1, AML.store(request, into: AML.index(pair, one)), AML.return(pair)),
                whenRevision(
                    2, AML.store(request, into: AML.index(triple, one)),
                    AML.store(parameter, into: AML.index(triple, AML.integer(2))), AML.return(triple))),
            when(4, AML.return(AML.integer(2))),
            when(
                5, AML.store(AML.name("LPPR"), into: AML.index(triple, one)),
                AML.store(AML.name("PPRP"), into: AML.index(triple, AML.integer(2))), AML.return(triple)),
            when(6, AML.return(AML.integer(3))),
            when(
                7, lookUp, AML.if(isNotImplemented, AML.return(one)),
                AML.if(isBlocked, AML.return(AML.integer(3))),
                whenRevision(1, AML.store(operation, into: request), AML.store(zero, into: parameter)),
                whenRevision(
                    2, AML.store(operation, into: request),
                    AML.store(AML.derefOf(AML.index(arguments, one)), into: parameter)),
                AML.return(zero)),
            when(8, lookUp, AML.return(permission)),
            AML.return(AML.buffer([0x00])))
        let memoryClear = AML.if(
            AML.equal(uuid, AML.uuid("376054ED-CC13-4675-901C-4756D7F2D45D")),
            when(0, AML.return(AML.buffer([0x03]))),
            when(
                1, AML.store(AML.derefOf(AML.index(arguments, zero)), into: operation),
                AML.store(operation, into: AML.name("MOVV")), AML.return(zero)))
        return AML.operationRegion("TPP2", systemMemory: base + 0x100, length: 0x5A)
            + AML.field(
                "TPP2", access: .any, update: .preserve,
                [("PPIN", 8), ("PPIP", 32), ("PPRP", 32), ("PPRQ", 32), ("PPRM", 32), ("LPPR", 32)])
            + AML.operationRegion("TPP3", systemMemory: base + 0x15A, length: 1)
            + AML.field("TPP3", access: .byte, update: .preserve, [("MOVV", 8)])
            // A region of its own for each operation's byte, since Windows' DerefOf does not read system memory.
            + AML.method(
                "TPFN", arguments: 1, serialized: true,
                AML.if(AML.not(AML.lessThan(AML.argument(0), AML.integer(0x100))), AML.return(zero)),
                AML.operationRegion(
                    "TPP1", systemMemory: AML.add(AML.integer(base), AML.argument(0), into: AML.nullName),
                    length: one),
                AML.field("TPP1", access: .byte, update: .preserve, [("TPPF", 8)]),
                AML.return(AML.name("TPPF")))
            // Packages a method fills and returns, as Windows mishandles one built in the method.
            + AML.declare("TPM2", AML.package([zero, zero]))
            + AML.declare("TPM3", AML.package([zero, zero, zero]))
            + AML.method("_DSM", arguments: 4, serialized: true, presence, memoryClear)
    }

    private static func link(_ index: Int) -> String {
        "LNK" + String(UnicodeScalar(UInt8(ascii: "A") + UInt8(index)))
    }

    // The host bridge (PCI Firmware Specification 3.3, 4.5), whose _OSC grants every PCI Express feature asked for.
    private func pciRoot() -> [UInt8] {
        let routes = (0..<32).flatMap { slot in
            (0..<4).map { pin in
                AML.package([
                    AML.integer(UInt64(slot) << 16 | 0xFFFF), AML.integer(UInt64(pin)),
                    AML.name("\\_SB." + Self.link((slot + pin) % 4)), AML.integer(0),
                ])
            }
        }
        let high = highPCIMemory.map { ResourceDescriptor.memory64(base: $0.lowerBound, length: UInt64($0.count)) }
        let windows = AML.resources(
            ResourceDescriptor.busNumbers(0...UInt16(MemoryMap.pciBusCount - 1)),
            ResourceDescriptor.memory(base: MemoryMap.pciMemory, length: MemoryMap.pciMemorySize), high ?? [],
            ResourceDescriptor.translatedPorts(length: MemoryMap.pciIOSize, translation: MemoryMap.pciIO))
        let control = AML.method(
            "_OSC", arguments: 4,
            AML.createDWordField(AML.argument(3), at: 0, named: "CDW1"),
            AML.if(
                AML.equal(AML.argument(0), AML.uuid("33DB4D5B-1FF7-401C-9657-7441C03DD766")),
                AML.createDWordField(AML.argument(3), at: 4, named: "CDW2"),
                AML.createDWordField(AML.argument(3), at: 8, named: "CDW3"),
                AML.store(AML.name("CDW2"), into: AML.name("SUPP")),
                AML.store(AML.name("CDW3"), into: AML.name("CTRL")),
                AML.and(AML.name("CTRL"), AML.integer(0x1F), into: AML.name("CTRL")),
                AML.if(
                    AML.not(AML.equal(AML.argument(1), AML.integer(1))),
                    AML.or(AML.name("CDW1"), AML.integer(0x08), into: AML.name("CDW1"))),
                AML.if(
                    AML.not(AML.equal(AML.name("CDW3"), AML.name("CTRL"))),
                    AML.or(AML.name("CDW1"), AML.integer(0x10), into: AML.name("CDW1"))),
                AML.store(AML.name("CTRL"), into: AML.name("CDW3")),
                AML.return(AML.argument(3))),
            AML.else(
                AML.or(AML.name("CDW1"), AML.integer(0x04), into: AML.name("CDW1")),
                AML.return(AML.argument(3))))
        let configurationSpace = AML.device(
            "RES0", AML.declare("_HID", AML.eisaID("PNP0C02")),
            AML.declare(
                "_CRS",
                AML.resources(
                    ResourceDescriptor.memory32Fixed(
                        base: MemoryMap.pciConfiguration, length: MemoryMap.pciConfigurationSize))))
        return AML.device(
            "PCI0", AML.declare("_HID", AML.eisaID("PNP0A08")), AML.declare("_CID", AML.eisaID("PNP0A03")),
            AML.declare("_SEG", AML.integer(0)), AML.declare("_BBN", AML.integer(0)),
            AML.declare("_UID", AML.integer(0)), AML.declare("_CCA", AML.integer(1)),
            AML.declare("_PRT", AML.package(routes)), AML.declare("_CRS", windows),
            AML.declare("SUPP", AML.integer(0)), AML.declare("CTRL", AML.integer(0)), control, configurationSpace)
    }
}

// The table loader's commands, 128 bytes each.
private struct Loader {
    enum Zone: UInt8 {
        case high = 1
        case fSegment = 2
    }

    private(set) var commands = Data()

    mutating func allocate(_ file: String, alignment: UInt32, zone: Zone) {
        append(1, Self.name(file) + AML.bytes(alignment) + [zone.rawValue])
    }

    // Adds the address of `pointee` to the offset into it that the pointer holds.
    mutating func addPointer(in file: String, at offset: Int, size: UInt8, to pointee: String) {
        append(2, Self.name(file) + Self.name(pointee) + AML.bytes(UInt32(offset)) + [size])
    }

    // The firmware writes the address of `pointee`, plus `offset`, into the guest-writable fw_cfg file `file`.
    mutating func writePointer(in file: String, at destination: Int, size: UInt8, to pointee: String, offset: Int) {
        append(
            4,
            Self.name(file) + Self.name(pointee) + AML.bytes(UInt32(destination)) + AML.bytes(UInt32(offset)) + [size])
    }

    mutating func addChecksum(in file: String, at offset: Int, start: Int, length: Int) {
        append(3, Self.name(file) + AML.bytes(UInt32(offset)) + AML.bytes(UInt32(start)) + AML.bytes(UInt32(length)))
    }

    private mutating func append(_ type: UInt32, _ body: [UInt8]) {
        var command = AML.bytes(type) + body
        command += [UInt8](repeating: 0, count: 128 - command.count)
        commands.append(contentsOf: command)
    }

    private static func name(_ file: String) -> [UInt8] {
        let bytes = Array(file.utf8.prefix(55))
        return bytes + [UInt8](repeating: 0, count: 56 - bytes.count)
    }
}
