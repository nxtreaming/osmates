import Foundation
import OSMatesDomain

/// What clients (the app, the command-line tool and later MCP) can ask of OSMates.
///
/// `VirtualMachineSupervisor` implements it inside `osmatesd`; clients in other processes use an XPC adapter.
public protocol VirtualMachineService: Sendable {
    func status() async throws -> ServiceStatus
    /// Starts a virtual machine in a new worker and returns its status, which is `starting` until the
    /// worker reports otherwise.
    func start(_ spec: VirtualMachineSpec) async throws -> VirtualMachineStatus
    /// Asks the machine's worker to shut the machine down.
    func stop(_ id: VirtualMachineID) async throws
    func virtualMachines() async throws -> [VirtualMachineStatus]
    /// Captures the machine's display.
    func screenshot(of id: VirtualMachineID) async throws -> Screenshot
    /// Performs keyboard and pointer actions on the machine, in order.
    func perform(_ actions: [InputAction], on id: VirtualMachineID) async throws

    /// The images machines can be created from.
    func images() async throws -> [GuestImage]
    /// Creates a machine in the library from an image, downloading the image the first time (ADR-0014, ADR-0015).
    func createMachine(_ request: MachineRequest) async throws -> MachineConfiguration
    /// Starts the library machine with this name or identifier.
    func startMachine(named name: String) async throws -> VirtualMachineStatus
    /// Removes a stopped machine and its files from the library.
    func deleteMachine(named name: String) async throws

    /// Snapshots a library machine (ADR-0013). A running machine keeps running; memory can be included only then.
    func createSnapshot(of machine: String, named name: String?, includingMemory: Bool) async throws
        -> SnapshotRecord
    func snapshots(of machine: String) async throws -> [SnapshotRecord]
    /// Returns the machine to a snapshot, stopping it first if it runs. A snapshot with memory resumes the machine
    /// where it was; one without boots it again if it was running.
    func revert(_ machine: String, to snapshot: String) async throws -> VirtualMachineStatus
    func deleteSnapshot(_ snapshot: String, of machine: String) async throws
}

/// The supervisor itself, as clients see it.
public struct ServiceStatus: Codable, Hashable, Sendable {
    public var processIdentifier: Int32
    public var startedAt: Date
    public var version: String
    /// Names of the shared networks the supervisor owns.
    public var sharedNetworks: [String]

    public init(processIdentifier: Int32, startedAt: Date, version: String, sharedNetworks: [String]) {
        self.processIdentifier = processIdentifier
        self.startedAt = startedAt
        self.version = version
        self.sharedNetworks = sharedNetworks
    }
}
