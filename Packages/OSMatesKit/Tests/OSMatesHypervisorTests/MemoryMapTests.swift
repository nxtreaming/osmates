import Foundation
import Testing

@testable import OSMatesHypervisor

// ADR-0018: the GIC's redistributor region, of the size this Mac's Hypervisor.framework gives, sits at its base with no
// device inside, and the device tree and the MADT describe all of it there.
@Suite struct MemoryMapTests {
    // The distributor's and the MSI frame's sizes are this Mac's.
    static let devices: [(name: String, base: UInt64, size: UInt64)] = [
        ("code flash", MemoryMap.codeFlash, MemoryMap.flashSize),
        ("variable flash", MemoryMap.variablesFlash, MemoryMap.flashSize),
        ("GIC distributor", MemoryMap.gicDistributor, 0x1_0000),
        ("MSI frame", MemoryMap.gicMessageFrame, 0x1_0000),
        ("UART", MemoryMap.uart, MemoryMap.deviceSize),
        ("RTC", MemoryMap.rtc, MemoryMap.deviceSize),
        ("fw_cfg", MemoryMap.firmwareConfiguration, 0x18),
        ("generic event device", MemoryMap.genericEvents, MemoryMap.deviceSize),
        ("power supply", MemoryMap.powerSupply, MemoryMap.deviceSize),
        ("TPM", MemoryMap.tpm, MemoryMap.tpmSize),
        ("TPM physical presence", MemoryMap.tpmPhysicalPresence, MemoryMap.tpmPhysicalPresenceSize),
        ("PCI memory", MemoryMap.pciMemory, MemoryMap.pciMemorySize),
        ("PCI I/O", MemoryMap.pciIO, MemoryMap.pciIOSize),
        ("PCI configuration", MemoryMap.pciConfiguration, MemoryMap.pciConfigurationSize),
        ("RAM", MemoryMap.ram, 1 << 30),
    ]

    static func overlaps(_ a: (base: UInt64, size: UInt64), _ b: (base: UInt64, size: UInt64)) -> Bool {
        a.base < b.base + b.size && b.base < a.base + a.size
    }

    @Test func endsTheRoomAtTheNextDevice() throws {
        let next = try #require(
            Self.devices.filter { $0.base >= MemoryMap.gicRedistributors }.min { $0.base < $1.base })
        #expect(next.name == "TPM")
        #expect(MemoryMap.gicRedistributors + MemoryMap.gicRedistributorRoom == next.base)
        #expect(MemoryMap.gicRedistributors % 0x1_0000 == 0, "this Mac's redistributor base alignment")
    }

    // Inside the 128 MiB from 0x0800_0000 that EDK2's ArmVirtQemu maps as device memory (QemuVirtMemInfoLib.c).
    @Test func placesTheRegionInsideTheFirmwaresPeripheralWindow() {
        let region = HypervisorLimitsTests.region
        #expect(region.base >= 0x0800_0000 && region.base + region.size <= 0x1000_0000)
    }

    @Test func overlapsNoDevice() {
        let region = HypervisorLimitsTests.region
        for device in Self.devices {
            #expect(!Self.overlaps((region.base, region.size), (device.base, device.size)), "\(device.name)")
            for other in Self.devices where other.name != device.name {
                #expect(!Self.overlaps((device.base, device.size), (other.base, other.size)), "\(device.name)")
            }
        }
    }

    // Every range of the device tree's nodes with two-cell addresses and sizes, by node.
    static func ranges(in node: DeviceTreeNode) -> [(name: String, base: UInt64, size: UInt64)] {
        var ranges: [(name: String, base: UInt64, size: UInt64)] = []
        for child in node.children where child.name != "cpus" {
            if let reg = child.properties.first(where: { $0.name == "reg" })?.value {
                let cells = stride(from: reg.startIndex, to: reg.endIndex, by: 4).map {
                    reg[$0..<$0 + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                }
                for start in stride(from: 0, to: cells.count, by: 4) {
                    let base = UInt64(cells[start]) << 32 | UInt64(cells[start + 1])
                    let size = UInt64(cells[start + 2]) << 32 | UInt64(cells[start + 3])
                    ranges.append((child.name, base, size))
                }
            }
            ranges += Self.ranges(in: child)
        }
        return ranges
    }

    @Test func describesTheWholeRegionInTheDeviceTree() throws {
        let tree = MachineDescription(
            cpuCount: 4, memorySize: 1 << 30, distributorSize: 0x1_0000,
            redistributorRegion: HypervisorLimitsTests.region,
            messageFrameSize: 0x1_0000, messageInterrupts: 96..<160, tpm: .fifo
        ).deviceTree()
        let ranges = Self.ranges(in: tree)
        let gic = ranges.filter { $0.name == "intc@8000000" }
        #expect(gic.map(\.base) == [0x0800_0000, 0x0A00_0000])
        #expect(gic.map(\.size) == [0x1_0000, 32 << 20])
        let region = HypervisorLimitsTests.region
        let others = ranges.filter { $0.name != "intc@8000000" }
        #expect(others.map(\.name).contains("tpm@c000000"))
        for range in others {
            #expect(!Self.overlaps((region.base, region.size), (range.base, range.size)), "\(range.name)")
        }
    }

    // EDK2 finds either interface by the FIFO's binding; the FIFO keeps its 20 KiB for Windows (ADR-0105).
    @Test(arguments: zip([TPMInterfaceKind.fifo, .commandResponseBuffer], [UInt64(0x5000), 0x1000]))
    func describesTheTPMWithItsInterfacesSize(_ kind: TPMInterfaceKind, size: UInt64) throws {
        let tree = MachineDescription(
            cpuCount: 4, memorySize: 1 << 30, distributorSize: 0x1_0000,
            redistributorRegion: HypervisorLimitsTests.region,
            messageFrameSize: 0x1_0000, messageInterrupts: 96..<160, tpm: kind
        ).deviceTree()
        let node = try #require(tree.children.first { $0.name == "tpm@c000000" })
        #expect(node.properties.first { $0.name == "compatible" }?.value == Data("tcg,tpm-tis-mmio\0".utf8))
        #expect(
            node.properties.first { $0.name == "interrupts" }?.value == Data([0, 0, 0, 0, 0, 0, 0, 10, 0, 0, 0, 4]),
            "SPI 10, level-triggered and active high")
        let tpm = Self.ranges(in: tree).filter { $0.name == "tpm@c000000" }
        #expect(tpm.map(\.base) == [0x0C00_0000] && tpm.map(\.size) == [size])
        #expect(kind.size == size)
        let presence = (MemoryMap.tpmPhysicalPresence, MemoryMap.tpmPhysicalPresenceSize)
        #expect(!Self.overlaps((MemoryMap.tpm, size), presence))
    }

    // Below the 64 wired SPIs, where message-signaled interrupts start.
    @Test func wiresEachDeviceToAnSPIOfItsOwn() {
        let lines =
            [MemoryMap.uartInterrupt, MemoryMap.rtcInterrupt, MemoryMap.genericEventInterrupt, MemoryMap.tpmInterrupt]
            + (0..<4).map { PCIInterrupts.first + $0 }
        #expect(Set(lines).count == lines.count)
        #expect(lines.allSatisfy { $0 < 64 })
    }

    // GICR structure: type 0xE, length 16, the discovery range's base and length (ACPI 6.5, 5.2.12.17).
    @Test func describesTheWholeRegionInTheMADT() throws {
        let cpuCount = 4
        let madt = try #require(try ACPITablesTests.tables(cpuCount: cpuCount)["APIC"])
        let offset = 44 + 80 * cpuCount + 24
        #expect(madt[offset] == 0x0E && madt[offset + 1] == 16)
        let base = madt[offset + 4..<offset + 12].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let length = madt[offset + 12..<offset + 16].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        #expect(base == 0x0A00_0000)
        #expect(length == 32 << 20)
    }
}
