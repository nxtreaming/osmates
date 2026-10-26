import Foundation
import OSMatesDomain
import Testing

@Suite struct ResourceLimitsTests {
    static let host = HostCapacity(
        processorCount: 12, memorySize: 24 << 30,
        virtualization: EngineLimits(cpuCounts: 1...64, memorySizes: (4 << 20)...(24 << 30)))

    @Test func intersectsHostEngineAndSystem() {
        let limits = ResourceLimits(host: Self.host, engine: .virtualization, requirements: nil)
        #expect(limits.cpuCounts == 1...12)
        #expect(limits.memorySizes == (128 << 20)...(24 << 30))
        #expect(limits.hostProcessors == 12 && limits.hostMemory == 24 << 30)
    }

    @Test func noRecordedMinimumMeansTheEnginesLimits() {
        let limits = ResourceLimits(host: Self.host, engine: .virtualization, requirements: nil)
        let required = ResourceLimits(
            host: Self.host, engine: .virtualization,
            requirements: MachineRequirements(cpuCount: 2, memorySize: 4 << 30))
        #expect(limits.cpuCounts.lowerBound == 1)
        #expect(required.cpuCounts.lowerBound == 2 && required.memorySizes.lowerBound == 4 << 30)
    }

    @Test func engineMachinesAreBoundByHostAndSystem() {
        let limits = ResourceLimits(host: Self.host, engine: .hypervisor, requirements: .windows)
        #expect(limits.cpuCounts == 2...12)
        #expect(limits.memorySizes == (4 << 30)...(24 << 30))
    }

    @Test func memoryIsWholeMebibytes() {
        let limits = ResourceLimits(host: Self.host, engine: .hypervisor, requirements: nil)
        #expect(throws: ResourceLimitsError.memoryNotInMebibytes((4 << 30) + 1)) {
            try limits.check(memorySize: (4 << 30) + 1)
        }
    }

    @Test func valuesOutsideTheLimitsNameTheRange() {
        let limits = ResourceLimits(host: Self.host, engine: .hypervisor, requirements: .windows)
        #expect(throws: ResourceLimitsError.cpuCount(13, allowed: 2...12)) { try limits.check(cpuCount: 13) }
        let error = ResourceLimitsError.memorySize(2 << 30, allowed: limits.memorySizes)
        #expect(error.description.contains("4 GiB to 24 GiB"))
    }

    @Test func requirementsComeFromTheSystem() {
        #expect(MachineRequirements.of(.windows, recorded: nil) == .windows)
        #expect(MachineRequirements.of(.linux, recorded: .windows) == .linux)
        let image = MachineRequirements(cpuCount: 2, memorySize: 4 << 30)
        #expect(MachineRequirements.of(.macOS, recorded: image) == image)
        #expect(MachineRequirements.of(.macOS, recorded: nil) == nil)
    }

    // A new machine meets the rule its later changes do: a Linux template's floor is the one `vm set` keeps.
    @Test func aTemplateGivesTheRuleItsMachinesKeep() throws {
        let debian = try #require(MachineTemplate.named("debian-13"))
        let created = ResourceLimits(of: debian, host: Self.host)
        let machine = MachineConfiguration(
            name: "dev", cpuCount: 2, memorySize: 4 << 30, diskSize: 32 << 30, network: nil,
            account: GuestAccount(user: "dat"))
        #expect(created == ResourceLimits(of: machine, host: Self.host))
        #expect(created.memorySizes.lowerBound == 512 << 20)
        let image = RestoreImage(
            url: URL(filePath: "/restore.ipsw"), build: "27A1", version: "27.1", minimumCPUCount: 6,
            minimumMemorySize: 12 << 30)
        let mac = ResourceLimits(of: .macOS, restoreImage: image, host: Self.host)
        #expect(mac.cpuCounts == 6...12 && mac.memorySizes == (12 << 30)...(24 << 30))
    }
}
