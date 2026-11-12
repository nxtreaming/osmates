import Foundation
import Hypervisor

// What Hypervisor.framework lets a machine have on this Mac, which only a process with the hypervisor entitlement can
// ask: vCPUs within the framework's limit, and memory above RAM's base within the largest guest address size. The
// GIC's redistributor region holds a redistributor for every vCPU the framework supports, whatever the machine has, and
// a host whose region does not fit its room in the memory map runs no machine (ADR-0018, ADR-0079).
struct HypervisorLimits: Equatable, Sendable {
    var maximumCPUCount: Int
    var redistributorRegionSize: UInt64
    var defaultAddressBits: UInt32
    var maximumAddressBits: UInt32

    static func host() throws -> HypervisorLimits {
        var cpus: UInt32 = 0
        try check(hv_vm_get_max_vcpu_count(&cpus), "hv_vm_get_max_vcpu_count")
        var region = 0
        try check(hv_gic_get_redistributor_region_size(&region), "hv_gic_get_redistributor_region_size")
        var standard: UInt32 = 0
        try check(hv_vm_config_get_default_ipa_size(&standard), "hv_vm_config_get_default_ipa_size")
        var largest: UInt32 = 0
        try check(hv_vm_config_get_max_ipa_size(&largest), "hv_vm_config_get_max_ipa_size")
        return HypervisorLimits(
            maximumCPUCount: Int(cpus), redistributorRegionSize: UInt64(region), defaultAddressBits: standard,
            maximumAddressBits: largest)
    }

    var cpuCounts: ClosedRange<Int> {
        1...max(1, maximumCPUCount)
    }

    // From its base the region ends at or below the next device; InterruptController checks the same.
    static func checkRedistributorRegion(_ size: UInt64) throws {
        guard size <= MemoryMap.gicRedistributorRoom else {
            throw HypervisorError.redistributorRegionTooLarge(size: size, room: MemoryMap.gicRedistributorRoom)
        }
    }

    var largestMemory: UInt64 {
        (UInt64(1) << UInt64(maximumAddressBits)) - MemoryMap.ram
    }

    // Whether the largest address size reaches the end of `window`.
    func holds(_ window: Range<UInt64>) -> Bool {
        maximumAddressBits >= 64 || window.upperBound <= UInt64(1) << UInt64(maximumAddressBits)
    }

    // The default address size, or the smallest larger one that holds the machine's RAM and the high PCI window it has,
    // which `holds` said fits; machines that fit keep the address space they always had.
    func addressBits(cpuCount: Int, memorySize: UInt64, highWindow: Range<UInt64>? = nil) throws -> UInt32 {
        try Self.checkRedistributorRegion(redistributorRegionSize)
        guard cpuCounts.contains(cpuCount) else {
            throw HypervisorError.overLimit(
                "\(cpuCount) vCPUs: this Mac's Hypervisor.framework runs \(cpuCounts.lowerBound) to "
                    + "\(cpuCounts.upperBound) for a machine")
        }
        guard memorySize <= largestMemory else {
            throw HypervisorError.overLimit(
                "\(memorySize >> 20) MiB of memory: this Mac's Hypervisor.framework addresses at most "
                    + "\(largestMemory >> 20) MiB above the machine's RAM base")
        }
        let top = max(MemoryMap.ram + memorySize, highWindow?.upperBound ?? 0)
        var bits = defaultAddressBits
        while bits < maximumAddressBits, UInt64(1) << UInt64(bits) < top {
            bits += 1
        }
        return bits
    }
}
