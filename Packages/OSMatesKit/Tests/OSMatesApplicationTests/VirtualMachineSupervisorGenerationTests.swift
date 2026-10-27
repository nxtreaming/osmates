import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0064: a Windows machine resumed from a snapshot with memory starts with a new VM generation, which the engine
// writes over the one its guest holds.
extension VirtualMachineSupervisorTests {
    @Test func revertsAWindowsMachineToItsMemoryWithANewGeneration() async throws {
        let supervisor = makeSupervisor()
        let machine = MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1600, height: 900), account: GuestAccount(user: "dat"))
        try await store.update(machine)
        let started = try await runMachine(machine, in: supervisor)
        let generation = try #require(started.spec.generation)
        let snapshot = try await supervisor.createSnapshot(of: "win", named: "warm", includingMemory: true)

        let revert = Task { try await supervisor.revert("win", to: "warm") }
        while control.powerOffCount == 0 { await Task.yield() }
        launcher.exit(7)
        _ = try await revert.value

        let assignment = try await supervisor.checkIn(machine.id, worker: 8, control: control)
        #expect(
            assignment.spec.savedState == .snapshot(store.bundle(for: machine.id).snapshot(snapshot.id).savedState.url))
        let renewed = try #require(assignment.spec.generation)
        #expect(renewed.value != generation.value)
        #expect(try await store.machines().first { $0.id == machine.id }?.generation == renewed)
    }
}
