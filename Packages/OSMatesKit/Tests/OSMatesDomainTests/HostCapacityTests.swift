import Foundation
import OSMatesDomain
import Testing

// ADR-0106: whether this Mac runs virtual machines travels with what osmatesd says of it.
@Suite struct HostCapacityTests {
    static let limits = EngineLimits(cpuCounts: 1...10, memorySizes: (128 << 20)...(28 << 30))

    @Test func supportsVirtualizationUnlessTold() throws {
        let host = HostCapacity(processorCount: 10, memorySize: 32 << 30, virtualization: Self.limits)
        #expect(host.virtualizationIsSupported)

        let guest = HostCapacity(
            processorCount: 4, memorySize: 8 << 30, virtualization: Self.limits, virtualizationIsSupported: false)
        let decoded = try JSONDecoder().decode(HostCapacity.self, from: JSONEncoder().encode(guest))
        #expect(decoded == guest && !decoded.virtualizationIsSupported)
    }

    @Test func saysWhyNoMachineRunsHere() {
        let explanation = HostCapacity.virtualizationUnavailable
        #expect(explanation.problem.description == "This Mac can't run virtual machines.")
        #expect(
            explanation.suggestion == "macOS says virtualization isn't available here, as inside a virtual machine.")
        #expect(explanation.kind == .failed && explanation.actions.isEmpty)
    }
}
