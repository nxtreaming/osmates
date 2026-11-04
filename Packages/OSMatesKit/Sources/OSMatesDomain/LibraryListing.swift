import Foundation

public struct ListedMachine: Codable, Hashable, Sendable, Identifiable {
    public var status: VirtualMachineStatus
    // Nil for a machine started from a spec file rather than the library.
    public var configuration: MachineConfiguration?
    // The job that compacts the machine's disk, which nothing else of the machine waits for (ADR-0053).
    public var compaction: JobID?
    // The names OSMates' ssh_config serves for a library machine (ADR-0056).
    public var ssh: SSHNames?
    // What its bundle and snapshots take, only when the listing asked; nil also when it could not be read (ADR-0124).
    public var space: MachineSpace?

    public init(
        status: VirtualMachineStatus, configuration: MachineConfiguration? = nil, compaction: JobID? = nil,
        ssh: SSHNames? = nil, space: MachineSpace? = nil
    ) {
        self.status = status
        self.configuration = configuration
        self.compaction = compaction
        self.ssh = ssh
        self.space = space
    }

    public var id: VirtualMachineID { status.id }
}

// Every machine osmatesd knows and every creation, as the app, `vm list` and `vm_list` show them. A worker that
// installs a system shows as its creation, not as a machine (ADR-0047). Its networks are the library's, also those no
// machine runs (ADR-0148).
public struct LibraryListing: Codable, Hashable, Sendable {
    public var machines: [ListedMachine]
    public var creations: [CreationStatus]
    public var networks: [KnownNetwork]

    public init(machines: [ListedMachine] = [], creations: [CreationStatus] = [], networks: [KnownNetwork] = []) {
        self.machines = machines
        self.creations = creations
        self.networks = networks
    }
}
