import Foundation
import OSMatesDomain

@testable import OSMatesApplication

// The configurations osmatesd stores for what its service gives clients as details.
extension VirtualMachineSupervisor {
    func stored(_ machine: MachineDetails) async throws -> MachineConfiguration {
        try await library.machine(named: machine.name)
    }

    func clone(_ request: CloneRequest) async throws -> MachineConfiguration {
        try await stored(try await cloneMachine(request))
    }

    func template(of name: String) async throws -> MachineConfiguration {
        try await stored(try await makeTemplate(of: name))
    }

    func machineAgain(from name: String) async throws -> MachineConfiguration {
        try await stored(try await removeTemplate(of: name))
    }
}
