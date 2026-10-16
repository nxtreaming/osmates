import Foundation

public struct ListedMachine: Codable, Hashable, Sendable, Identifiable {
    public var status: VirtualMachineStatus
    // Nil for a machine started from a spec file rather than the library.
    public var configuration: MachineConfiguration?
    // The job that compacts the machine's disk, which nothing else of the machine waits for (ADR-0053).
    public var compaction: JobID?

    public init(status: VirtualMachineStatus, configuration: MachineConfiguration? = nil, compaction: JobID? = nil) {
        self.status = status
        self.configuration = configuration
        self.compaction = compaction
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
