import Foundation

public struct ListedMachine: Codable, Hashable, Sendable, Identifiable {
    public var status: VirtualMachineStatus
    // Nil for a machine started from a spec file rather than the library.
    public var configuration: MachineConfiguration?

    public init(status: VirtualMachineStatus, configuration: MachineConfiguration? = nil) {
        self.status = status
        self.configuration = configuration
    }

    public var id: VirtualMachineID { status.id }
}

// Every machine osmatesd knows and every creation, as the app, `vm list` and `vm_list` show them. A worker that
// installs a system shows as its creation, not as a machine (ADR-0047).
public struct LibraryListing: Codable, Hashable, Sendable {
    public var machines: [ListedMachine]
    public var creations: [CreationStatus]

    public init(machines: [ListedMachine] = [], creations: [CreationStatus] = []) {
        self.machines = machines
        self.creations = creations
    }
}
