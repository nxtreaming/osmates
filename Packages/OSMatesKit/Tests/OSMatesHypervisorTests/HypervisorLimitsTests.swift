import Foundation
import Testing

@testable import OSMatesHypervisor

// What Hypervisor.framework gives a machine, from the numbers this Mac reported: 64 vCPUs with 128 KiB redistributors,
// so a region of 64 × 128 KiB, a 36-bit default and a 40-bit largest address size (ADR-0079).
@Suite struct HypervisorLimitsTests {
    static let mac = HypervisorLimits(
        maximumCPUCount: 64, redistributorRegionSize: 64 * (128 << 10), defaultAddressBits: 36, maximumAddressBits: 40)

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

    // The region holds every supported vCPU's redistributor, so one machine's count does not make it fit.
    @Test func runsNothingWhenTheRedistributorRegionPassesTheUART() throws {
        let wide = HypervisorLimits(
            maximumCPUCount: 512, redistributorRegionSize: 512 * (128 << 10), defaultAddressBits: 36,
            maximumAddressBits: 40)
        #expect(wide.cpuCounts == 1...512)
        #expect(throws: HypervisorError.self) { try wide.addressBits(cpuCount: 1, memorySize: 1 << 30) }
        #expect(HypervisorLimits.redistributorsFit(Self.mac.redistributorRegionSize))
    }

    @Test func refusesMoreCPUsThanTheHypervisor() {
        #expect(Self.mac.cpuCounts == 1...64)
        #expect(throws: HypervisorError.self) { try Self.mac.addressBits(cpuCount: 65, memorySize: 1 << 30) }
    }
}
