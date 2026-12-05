import Foundation

public struct ListedMachine: Codable, Hashable, Sendable, Identifiable {
    public var status: VirtualMachineStatus
    // Nil for a machine started from a spec file rather than the library.
    public var configuration: MachineDetails?
    // The job that compacts the machine's disk, which nothing else of the machine waits for (ADR-0053).
    public var compaction: JobID?
    // The names OSMates' ssh_config serves for a library machine (ADR-0056).
    public var ssh: SSHNames?
    // What its bundle and snapshots take, only when the listing asked; nil also when it could not be read (ADR-0124).
    public var space: MachineSpace?
    // The name and UUID of a library machine's bundle's volume when that isn't the startup volume, the bundle's path,
    // which an offline machine has none of, and the job that moves it to another volume (ADR-0159).
    public var volume: String?
    public var volumeID: String?
    public var bundle: String?
    public var move: JobID?

    public init(
        status: VirtualMachineStatus, configuration: MachineConfiguration? = nil, compaction: JobID? = nil,
        ssh: SSHNames? = nil, space: MachineSpace? = nil, volume: String? = nil, volumeID: String? = nil,
        bundle: String? = nil, move: JobID? = nil
    ) {
        self.status = status
        self.configuration = configuration.map(MachineDetails.init)
        self.compaction = compaction
        self.ssh = ssh
        self.space = space
        self.volume = volume
        self.volumeID = volumeID
        self.bundle = bundle
        self.move = move
    }

    public var id: VirtualMachineID { status.id }
}

// Every machine osmatesd knows and every creation, as the app, `vm list` and `vm_list` show them. A worker that
// installs a system shows as its creation, not as a machine (ADR-0047). Its networks are the library's, also those no
// machine runs (ADR-0148). Its volumes are those machines are on or can go to, also those not attached (ADR-0159).
public struct LibraryListing: Codable, Hashable, Sendable {
    public var machines: [ListedMachine]
    public var creations: [CreationStatus]
    public var networks: [KnownNetwork]
    public var volumes: [MachineVolume]

    public init(
        machines: [ListedMachine] = [], creations: [CreationStatus] = [], networks: [KnownNetwork] = [],
        volumes: [MachineVolume] = []
    ) {
        self.machines = machines
        self.creations = creations
        self.networks = networks
        self.volumes = volumes
    }

    // The library's names as a client sees them, offline machines among its machines (ADR-0235 point 4).
    public var nameIndex: MachineNameIndex {
        MachineNameIndex(
            machines.compactMap { machine in
                machine.configuration.map {
                    MachineNameIndex.Entry(.machine(machine.id), name: $0.name, hostName: $0.hostName)
                }
            }
                + creations.map { MachineNameIndex.Entry(.creation($0.id), name: $0.name, hostName: $0.hostName) })
    }
}
