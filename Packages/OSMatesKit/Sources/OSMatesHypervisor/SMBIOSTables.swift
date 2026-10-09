import Foundation
import OSMatesDomain

// SMBIOS 3.1 structures (DSP0134), the first version with ARMv8 processors, in the fw_cfg files of QEMU's virt
// machine, which EDK2's ArmVirtQemu installs (ADR-0039). The firmware adds its own BIOS Information (type 0).
struct SMBIOSTables {
    let machine: VirtualMachineID
    let serialNumber: String
    let cpuCount: Int
    let memorySize: UInt64
    // vCPU 0's MIDR_EL1.
    let processorID: UInt64

    init(spec: VirtualMachineSpec, processorID: UInt64) {
        machine = spec.id
        serialNumber = MachineIdentity(machine: spec.id).serial(of: "system")
        cpuCount = spec.cpuCount
        memorySize = spec.memorySize
        self.processorID = processorID
    }

    static let tablesFile = "etc/smbios/smbios-tables"
    static let anchorFile = "etc/smbios/smbios-anchor"

    // By Microsoft's SMBIOS guidance for Windows, the family does not name the maker, and the product is the family
    // followed by the model.
    static let manufacturer = "OSMates"
    static let family = "Virtual Machine"
    static let product = "Virtual Machine Arm64"
    static let processorVersion = "OSMates Virtual CPU"

    func files() -> [FirmwareConfiguration.File] {
        let structures = [
            system(), baseboard(), chassis(), processor(), memoryArray(), memoryDevice(), mappedAddress(), boot(),
            Structure(type: 127),
        ]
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

    private static func handle(of type: UInt8) -> UInt16 {
        UInt16(type) << 8
    }

    // MARK: - Structures

    // A formatted area after the 4-byte header, then strings numbered from 1 (6.1.3).
    private struct Structure {
        let type: UInt8
        var fields: [UInt8] = []
        private var strings: [String] = []

        init(type: UInt8) {
            self.type = type
        }

        mutating func string(_ value: String) -> UInt8 {
            strings.append(value)
            return UInt8(strings.count)
        }

        var encoded: [UInt8] {
            var bytes = [type, UInt8(4 + fields.count)] + AML.bytes(SMBIOSTables.handle(of: type)) + fields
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

    // Processor Information (7.5): one ARMv8 socket with a core for each vCPU, whose speeds are unknown.
    private func processor() -> Structure {
        var processor = Structure(type: 4)
        let socket = processor.string("CPU 0")
        let maker = processor.string(Self.manufacturer)
        let version = processor.string(Self.processorVersion)
        let count = UInt8(clamping: cpuCount)
        let wideCount = UInt16(clamping: cpuCount)
        // 64-bit capable, multi-core, execute protection.
        let characteristics: UInt16 = 1 << 2 | (cpuCount > 1 ? 1 << 3 : 0) | 1 << 5
        processor.fields = [socket, 0x03, 0xFE, maker]
        processor.fields += AML.bytes(UInt32(truncatingIfNeeded: processorID)) + AML.bytes(UInt32(0)) + [version, 0]
        processor.fields += AML.bytes(UInt16(0)) + AML.bytes(UInt16(0)) + AML.bytes(UInt16(0)) + [0x41, 0x06]
        processor.fields += AML.bytes(UInt16.max) + AML.bytes(UInt16.max) + AML.bytes(UInt16.max) + [0, 0, 0]
        processor.fields += [count, count, count] + AML.bytes(characteristics) + AML.bytes(UInt16(0x0101))
        processor.fields += AML.bytes(wideCount) + AML.bytes(wideCount) + AML.bytes(wideCount)
        return processor
    }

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
