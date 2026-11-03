import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// The microphone's refusal comes after the permission check, and an agent's start takes the lease first, so its run
// has no source (ADR-0144 points 6 and 7).
extension AgentGateTests {
    func recordingMac() async throws -> MachineConfiguration {
        let machine = MachineConfiguration(
            name: "mac", operatingSystem: .macOS, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2), account: GuestAccount(user: "ana"),
            sound: SoundSettings(muted: false, microphone: true))
        try await world.store.update(machine)
        return machine
    }

    @Test func anAgentWithoutAccessLearnsNothingOfTheMicrophone() async throws {
        let mac = try await recordingMac()
        _ = try await world.supervisor.startMachine(named: "mac")
        let assignment = try await world.supervisor.checkIn(mac.id, worker: 7, control: world.control)
        try await world.supervisor.report(.running, detail: nil, for: mac.id)
        #expect(assignment.spec.frameworkSound?.records == true)
        let gate = world.gate(try await world.session())

        await #expect(
            throws: ServiceError.notPermitted(PermissionDenial(operation: "mac", reason: .nothingToControl))
        ) {
            _ = try await gate.acquireControl(of: "mac", minutes: nil, waiting: .zero)
        }
        try await world.grant([.input], on: .machine("mac"))
        await #expect(throws: ServiceError.controlRefusedForMicrophone(machine: "mac")) {
            _ = try await gate.acquireControl(of: "mac", minutes: nil, waiting: .zero)
        }
    }

    @Test func anAgentsStartOfAMacOSMachineHasNoInput() async throws {
        let mac = try await recordingMac()
        try await world.grant([.lifecycle], on: .machine("mac"), for: .always)
        let gate = world.gate(try await world.session())

        _ = try await gate.startMachine(named: "mac", options: StartOptions())
        let assignment = try await world.supervisor.checkIn(mac.id, worker: 7, control: world.control)

        #expect(assignment.spec.frameworkSound == FrameworkSound(plays: true, records: false))
        #expect(try await world.supervisor.info(of: "mac").control != nil)
    }
}
