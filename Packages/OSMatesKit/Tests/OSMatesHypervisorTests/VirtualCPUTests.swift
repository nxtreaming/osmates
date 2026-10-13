import Testing

@testable import OSMatesHypervisor

@Suite struct VirtualCPUTests {
    final class Machine: MachineContext, @unchecked Sendable {
        var cpus: [VirtualCPU] = []
        let bus = MMIOBus(devices: [])
        let isStopping = true
        let resets = 0

        func enterGuest() -> UInt64? { nil }
        func leaveGuest() {}
        func cpu(withAffinity mpidr: UInt64) -> VirtualCPU? { nil }
        func powerOff() {}
        func reset() {}
        func fail(_ reason: String) {}
    }

    // A machine holds its vCPUs, and a window kept after its stop must not keep its guest memory (ADR-0048).
    @Test func aStoppedMachineGoesWithItsVCPUs() {
        var machine: Machine? = Machine()
        weak let released = machine
        if let machine {
            machine.cpus = (0..<2).map { VirtualCPU(index: $0, machine: machine) }
        }

        machine = nil

        #expect(released == nil)
    }
}
