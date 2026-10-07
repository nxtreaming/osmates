import Foundation
import OSMatesDomain

public protocol VirtualMachineService: Sendable {
    func status() async throws -> ServiceStatus
    // Returns status `starting` until the worker reports otherwise.
    func start(_ spec: VirtualMachineSpec) async throws -> VirtualMachineStatus
    func stop(_ id: VirtualMachineID) async throws
    func virtualMachines() async throws -> [VirtualMachineStatus]
    func screenshot(of id: VirtualMachineID) async throws -> Screenshot
    func perform(_ actions: [InputAction], on id: VirtualMachineID) async throws
    // Waits while the machine starts and its guest boots (ADR-0016).
    func run(_ command: GuestCommand, in id: VirtualMachineID) async throws -> GuestCommandResult
    func readFile(_ path: String, offset: UInt64, length: Int, in id: VirtualMachineID) async throws
        -> GuestFileChunk
    func writeFile(_ chunk: GuestFileWrite, in id: VirtualMachineID) async throws
    // Waits, like the other guest requests, until the guest agent answers.
    func guestInfo(of id: VirtualMachineID) async throws -> GuestInfo

    func images() async throws -> [GuestImage]
    func createMachine(_ request: MachineRequest) async throws -> MachineConfiguration
    func startMachine(named name: String) async throws -> VirtualMachineStatus
    func deleteMachine(named name: String) async throws

    // Memory can be included only while the machine runs.
    func createSnapshot(of machine: String, named name: String?, includingMemory: Bool) async throws
        -> SnapshotRecord
    func snapshots(of machine: String) async throws -> [SnapshotRecord]
    // A snapshot with memory resumes the machine; one without boots it again if it was running.
    func revert(_ machine: String, to snapshot: String) async throws -> VirtualMachineStatus
    func deleteSnapshot(_ snapshot: String, of machine: String) async throws
}

public struct ServiceStatus: Codable, Hashable, Sendable {
    public var processIdentifier: Int32
    public var startedAt: Date
    public var version: String
    public var sharedNetworks: [String]

    public init(processIdentifier: Int32, startedAt: Date, version: String, sharedNetworks: [String]) {
        self.processIdentifier = processIdentifier
        self.startedAt = startedAt
        self.version = version
        self.sharedNetworks = sharedNetworks
    }
}
