import Foundation
import OSMatesDomain

// SMBIOS 3.1 structures (DSP0134), the first version with ARMv8 processors, in the fw_cfg files of QEMU's virt
// machine, which EDK2's ArmVirtQemu installs (ADR-0039), and the vCPU's caches (ADR-0076). The firmware adds its own
// BIOS Information (type 0).
struct SMBIOSTables {
    let machine: VirtualMachineID
    let serialNumber: String
    let cpuCount: Int
    let memorySize: UInt64
    let processor: ProcessorModel
    let caches: [ProcessorCache]

    init(spec: VirtualMachineSpec, processor: ProcessorModel, caches: [ProcessorCache]) {
        machine = spec.id
        serialNumber = MachineIdentity(machine: spec.id).serial(of: "system")
        cpuCount = spec.cpuCount
        memorySize = spec.memorySize
        self.processor = processor
        self.caches = caches
    }

    static let tablesFile = "etc/smbios/smbios-tables"
    static let anchorFile = "etc/smbios/smbios-anchor"

    // By Microsoft's SMBIOS guidance for Windows, the family does not name the maker, and the product is the family
    // followed by the model.
    static let manufacturer = "OSMates"
    static let family = "Virtual Machine"
    static let product = "Virtual Machine Arm64"

    func files() -> [FirmwareConfiguration.File] {
        let structures =
            [system(), baseboard(), chassis(), processorInformation()] + caches.indices.map(cache(at:))
            + [memoryArray(), memoryDevice(), mappedAddress(), boot(), Structure(type: 127)]
        let tables = structures.flatMap(\.encoded)
        return [
            FirmwareConfiguration.File(name: Self.tablesFile, data: Data(tables)),
            FirmwareConfiguration.File(name: Self.anchorFile, data: Data(Self.entryPoint(tablesSize: tables.count))),
        ]
    }

    // The 64-bit entry point (5.2.2). The firmware moves the tables, so the address stays 0.
    private static func entryPoint(tablesSize: Int) -> [UInt8] {
        var anchor = Array("_SM3_".utf8) + [0, 0x18, 3, 1, 0, 1, 0]
        anchor += AML.bytes(UInt32(tablesSize)) + AML.bytes(UInt64(0))
        anchor[5] = 0 &- anchor.reduce(0, &+)
        return anchor
    }

    private static func handle(of type: UInt8, index: Int = 0) -> UInt16 {
        UInt16(type) << 8 | UInt16(index)
    }

    // MARK: - Structures

    // A formatted area after the 4-byte header, then strings numbered from 1 (6.1.3).
    private struct Structure {
        let type: UInt8
        // Of the structures of its type.
        let index: Int
        var fields: [UInt8] = []
        private var strings: [String] = []

        init(type: UInt8, index: Int = 0) {
            self.type = type
            self.index = index
        }

        mutating func string(_ value: String) -> UInt8 {
            strings.append(value)
            return UInt8(strings.count)
        }

        var encoded: [UInt8] {
            var bytes =
                [type, UInt8(4 + fields.count)] + AML.bytes(SMBIOSTables.handle(of: type, index: index)) + fields
            bytes += strings.flatMap { Array($0.utf8) + [0] }
            bytes += strings.isEmpty ? [0, 0] : [0]
            return bytes
        }
    }

    // System Information (7.2), woken by the power switch, with no version or SKU.
    private func system() -> Structure {
        var system = Structure(type: 1)
        let maker = system.string(Self.manufacturer)
        let product = system.string(Self.product)
        let serial = system.string(serialNumber)
        let family = system.string(Self.family)
        system.fields = [maker, product, 0, serial] + machine.rawValue.mixedEndianBytes + [0x06, 0, family]
        return system
    }

    // Baseboard Information (7.3): the motherboard, which hosts the others, in the chassis.
    private func baseboard() -> Structure {
        var board = Structure(type: 2)
        let maker = board.string(Self.manufacturer)
        let product = board.string(Self.product)
        let serial = board.string(serialNumber)
        board.fields = [maker, product, 0, serial, 0, 0x01, 0] + AML.bytes(Self.handle(of: 3)) + [0x0A, 0]
        return board
    }

    // System Enclosure (7.4) of type Other, in safe states and without security.
    private func chassis() -> Structure {
        var chassis = Structure(type: 3)
        let maker = chassis.string(Self.manufacturer)
        let serial = chassis.string(serialNumber)
        chassis.fields = [maker, 0x01, 0, serial, 0, 0x03, 0x03, 0x03, 0x03] + AML.bytes(UInt32(0)) + [0, 0, 0, 0, 0]
        return chassis
    }

    // Processor Information (7.5): one ARMv8 socket with a core for each vCPU, as the machine's processor names it
    // (ADR-0096). Processor ID is MIDR_EL1 and then zero (7.5.3.3); External Clock is unknown.
    private func processorInformation() -> Structure {
        var structure = Structure(type: 4)
        let socket = structure.string("CPU 0")
        let maker = structure.string(processor.manufacturer)
        let version = structure.string(processor.name)
        let count = UInt8(clamping: cpuCount)
        let wideCount = UInt16(clamping: cpuCount)
        // 64-bit capable, multi-core, execute protection.
        let characteristics: UInt16 = 1 << 2 | (cpuCount > 1 ? 1 << 3 : 0) | 1 << 5
        structure.fields = [socket, 0x03, 0xFE, maker]
        structure.fields += AML.bytes(processor.midr) + AML.bytes(UInt32(0)) + [version, 0]
        structure.fields += AML.bytes(UInt16(0)) + AML.bytes(processor.clockSpeed) + AML.bytes(processor.clockSpeed)
        structure.fields += [0x41, 0x06]
        structure.fields += (1...3).flatMap { AML.bytes(cacheHandle(ofLevel: $0)) } + [0, 0, 0]
        structure.fields += [count, count, count] + AML.bytes(characteristics) + AML.bytes(UInt16(0x0101))
        structure.fields += AML.bytes(wideCount) + AML.bytes(wideCount) + AML.bytes(wideCount)
        return structure
    }

    // The last structure of the level, its data cache when it has one, as EDK2's processor driver ends up with; FFFFh
    // without a cache.
    private func cacheHandle(ofLevel level: Int) -> UInt16 {
        caches.indices.last { caches[$0].level == level }.map { Self.handle(of: 7, index: $0) } ?? .max
    }

    // Cache Information (7.8), as EDK2's processor driver for Arm hardware writes it: internal and enabled, write-back
    // but for instructions, its SRAM, speed and error correction unknown. The size is the level's total in the socket,
    // as 7.8.1 asks, where EDK2 gives one core's.
    private func cache(at index: Int) -> Structure {
        let cache = caches[index]
        var structure = Structure(type: 7, index: index)
        let (kind, type): (String, UInt8) =
            switch cache.kind {
            case .instruction: ("Instruction ", 0x03)
            case .data: ("Data ", 0x04)
            case .unified: ("", 0x05)
            }
        let socket = structure.string("L\(cache.level) \(kind)Cache")
        let mode: UInt16 = cache.kind == .instruction ? 3 : 1
        let configuration = mode << 8 | 1 << 7 | UInt16(cache.level - 1)
        let instances = cache.isShared ? 1 : UInt64(max(cpuCount, 1))
        let (size, wideSize) = Self.cacheSizes(kibibytes: Self.units(UInt64(cache.size) * instances, of: 1 << 10))
        structure.fields = [socket] + AML.bytes(configuration) + AML.bytes(size) + AML.bytes(size)
        structure.fields += AML.bytes(UInt16(0x0002)) + AML.bytes(UInt16(0x0002)) + [0, 0x02, type]
        structure.fields += [Self.associativity[cache.ways] ?? 0x01] + AML.bytes(wideSize) + AML.bytes(wideSize)
        return structure
    }

    // The 16-bit and 32-bit sizes (7.8.1): KiB below 32 MiB, then 64 KiB units with the granularity bit in both, and
    // FFFFh in the 16-bit one above 2047 MiB.
    private static func cacheSizes(kibibytes: UInt64) -> (UInt16, UInt32) {
        guard kibibytes >= 0x8000 else { return (UInt16(kibibytes), UInt32(kibibytes)) }
        let blocks = units(kibibytes, of: 64)
        let wide = 0x8000_0000 | UInt32(min(blocks, 0x7FFF_FFFF))
        return (kibibytes <= 2047 << 10 ? 0x8000 | UInt16(blocks) : .max, wide)
    }

    // Ways to the values of Associativity (7.8.5); any other count is Other.
    private static let associativity: [UInt32: UInt8] = [
        1: 0x03, 2: 0x04, 4: 0x05, 8: 0x07, 16: 0x08, 12: 0x09, 24: 0x0A, 32: 0x0B, 48: 0x0C, 64: 0x0D, 20: 0x0E,
    ]

    // Physical Memory Array (7.17) of system memory without error correction, holding one device.
    private func memoryArray() -> Structure {
        var array = Structure(type: 16)
        let kibibytes = Self.units(memorySize, of: 1 << 10)
        let fits = kibibytes < 0x8000_0000
        array.fields = [0x01, 0x03, 0x03] + AML.bytes(fits ? UInt32(kibibytes) : 0x8000_0000)
        array.fields += AML.bytes(UInt16(0xFFFE)) + AML.bytes(UInt16(1)) + AML.bytes(fits ? 0 : memorySize)
        return array
    }

    // Memory Device (7.18) holding all of the machine's memory. Extended Size stays 0 below 32 GiB - 1 MiB (7.18.5).
    private func memoryDevice() -> Structure {
        var device = Structure(type: 17)
        let locator = device.string("Memory")
        let mebibytes = Self.units(memorySize, of: 1 << 20)
        let fits = mebibytes < 0x7FFF
        device.fields = AML.bytes(Self.handle(of: 16)) + AML.bytes(UInt16(0xFFFE)) + AML.bytes(UInt16(64))
        device.fields += AML.bytes(UInt16(64)) + AML.bytes(fits ? UInt16(mebibytes) : 0x7FFF)
        device.fields += [0x01, 0, locator, 0, 0x07] + AML.bytes(UInt16(0x0002)) + AML.bytes(UInt16(0))
        device.fields += [0, 0, 0, 0, 0] + AML.bytes(fits ? 0 : UInt32(mebibytes))
        device.fields += AML.bytes(UInt16(0)) + AML.bytes(UInt16(0)) + AML.bytes(UInt16(0)) + AML.bytes(UInt16(0))
        return device
    }

    // Memory Array Mapped Address (7.20): where the memory is, from its first kibibyte to the one holding its last
    // byte.
    private func mappedAddress() -> Structure {
        var mapped = Structure(type: 19)
        let first = MemoryMap.ram
        let last = MemoryMap.ram + memorySize - 1
        let fits = last >> 10 < 0xFFFF_FFFF
        mapped.fields =
            fits
            ? AML.bytes(UInt32(first >> 10)) + AML.bytes(UInt32(last >> 10))
            : AML.bytes(UInt32.max) + AML.bytes(UInt32.max)
        mapped.fields += AML.bytes(Self.handle(of: 16)) + [1]
        mapped.fields += fits ? AML.bytes(UInt64(0)) + AML.bytes(UInt64(0)) : AML.bytes(first) + AML.bytes(last)
        return mapped
    }

    // System Boot Information (7.33): no errors.
    private func boot() -> Structure {
        var boot = Structure(type: 32)
        boot.fields = [0, 0, 0, 0, 0, 0, 0]
        return boot
    }

    // A size in whole units, rounded up so that SMBIOS never gives less memory than the OS finds.
    private static func units(_ size: UInt64, of unit: UInt64) -> UInt64 {
        size / unit + (size % unit == 0 ? 0 : 1)
    }
}
