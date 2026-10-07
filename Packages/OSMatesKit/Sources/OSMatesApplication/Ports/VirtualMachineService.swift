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
