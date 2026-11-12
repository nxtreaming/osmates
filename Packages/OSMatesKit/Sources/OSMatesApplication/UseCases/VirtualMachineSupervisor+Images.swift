import Foundation
import OSMatesDomain

// A template's files for a push, and a pulled template's arrival in the library (ADR-0186).
extension VirtualMachineSupervisor {
    // In the template's settings turn, which Turn Back into Machine takes too, so that what is opened is a template's
    // files, which nothing writes.
    func openTemplate<Opened: Sendable>(
        named name: String, _ open: @Sendable (MachineConfiguration) async throws -> Opened
    ) async throws -> (template: MachineConfiguration, opened: Opened) {
        if let creation = try await library.creation(named: name) {
            throw ServiceError.creationExists(creation.name, interrupted: !isWorkedOn(creation.id))
        }
        let found = try await library.machine(named: name)
        let turn = Turn(machine: found.id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        let machine = try await library.machine(named: name)
        guard machine.isTemplate else { throw ServiceError.notATemplate(machine.name) }
        try refuseWhileBusy(machine.id, name: machine.name)
        try await refuseHeldElsewhere(machine)
        return (machine, try await open(machine))
    }

    // Its files join the library, and its clients hear of it as of a creation's machine.
    func joinPulledTemplate(_ template: MachineConfiguration, _ commit: @Sendable () async throws -> Void)
        async throws
    {
        try await commit()
        await library.joinedPulledTemplate(template)
        append(.created, for: template.id, name: template.name, configuration: template)
    }
}
