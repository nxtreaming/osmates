import Foundation
import Testing

@testable import OSMatesHypervisor

// What Hypervisor.framework gives a machine, from the numbers this Mac reported (ADR-0018, ADR-0079): 64 vCPUs, a
// redistributor region of 32 MiB, which is 256 redistributors of 128 KiB, a 36-bit default and a 40-bit largest
// address size.
@Suite struct HypervisorLimitsTests {
    static let mac = HypervisorLimits(
        maximumCPUCount: 64, redistributorRegionSize: 256 * (128 << 10), defaultAddressBits: 36,
        maximumAddressBits: 40)
    static let region = InterruptController.RedistributorRegion(
        base: MemoryMap.gicRedistributors, size: mac.redistributorRegionSize)

    @Test func choosesTheSmallestAddressSizeThatHoldsTheRAM() throws {
        #expect(try Self.mac.addressBits(cpuCount: 4, memorySize: 8 << 30) == 36, "the default holds 63 GiB")
        #expect(try Self.mac.addressBits(cpuCount: 4, memorySize: 63 << 30) == 36)
        #expect(try Self.mac.addressBits(cpuCount: 4, memorySize: 64 << 30) == 37)
        #expect(try Self.mac.addressBits(cpuCount: 4, memorySize: 200 << 30) == 38)
    }

    @Test func refusesMemoryAboveTheLargestAddressSize() {
        #expect(Self.mac.largestMemory == (1 << 40) - (1 << 30))
        #expect(throws: HypervisorError.self) { try Self.mac.addressBits(cpuCount: 4, memorySize: 1 << 40) }
    }

    @Test func runsMachinesOnThisMacsRedistributorRegion() throws {
        #expect(MemoryMap.gicRedistributorRoom == 32 << 20)
        #expect(try Self.mac.addressBits(cpuCount: 1, memorySize: 1 << 30) == 36)
        #expect(try Self.mac.addressBits(cpuCount: 64, memorySize: 1 << 30) == 36)
        try HypervisorLimits.checkRedistributorRegion(Self.mac.redistributorRegionSize)
    }

    // The region holds every supported vCPU's redistributor, so one machine's count does not make it fit.
    @Test func refusesARegionPastTheNextDeviceNamingBothSizes() throws {
        let wide = HypervisorLimits(
            maximumCPUCount: 512, redistributorRegionSize: 512 * (128 << 10), defaultAddressBits: 36,
            maximumAddressBits: 40)
        #expect(wide.cpuCounts == 1...512)
        let refusal = HypervisorError.redistributorRegionTooLarge(size: 64 << 20, room: 32 << 20)
        #expect(throws: refusal) { try wide.addressBits(cpuCount: 1, memorySize: 1 << 30) }
        #expect(throws: refusal) { try HypervisorLimits.checkRedistributorRegion(64 << 20) }
        #expect(
            refusal.description
                == "This Mac's Hypervisor.framework gives the GIC a redistributor region of 64 MiB, and the engine's "
                + "memory map has room for 32 MiB, so the engine runs no machine.")
        #expect(throws: HypervisorError.redistributorRegionTooLarge(size: (32 << 20) + 0x1_0000, room: 32 << 20)) {
            try HypervisorLimits.checkRedistributorRegion((32 << 20) + 0x1_0000)
        }
        #expect(
            HypervisorError.redistributorRegionTooLarge(size: (32 << 20) + 0x1_0000, room: 32 << 20).description
                .contains("region of 32832 KiB"))
    }

    @Test func refusesMoreCPUsThanTheHypervisor() {
        #expect(Self.mac.cpuCounts == 1...64)
        #expect(throws: HypervisorError.self) { try Self.mac.addressBits(cpuCount: 65, memorySize: 1 << 30) }
    }
}
