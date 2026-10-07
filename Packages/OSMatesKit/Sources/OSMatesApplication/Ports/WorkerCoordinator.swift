import OSMatesDomain

/// The conversation between a worker and the supervisor that launched it.
///
/// `VirtualMachineSupervisor` implements it inside `osmatesd`; workers use an XPC adapter.
public protocol WorkerCoordinator: Sendable {
    /// Called once by a newly launched worker. Returns the machine to run and, for a machine on a shared
    /// network, the lease on that network.
    func checkIn(_ id: VirtualMachineID, worker: Int32) async throws -> MachineAssignment
    func report(_ state: VirtualMachineState, detail: String?, for id: VirtualMachineID) async throws
}

/// What a worker is asked to run.
public struct MachineAssignment: Codable, Hashable, Sendable {
    public var spec: VirtualMachineSpec
    /// Set when the machine joins a network that the supervisor owns (`NetworkOwnership.daemon`).
    public var sharedNetwork: NetworkLease?

    public init(spec: VirtualMachineSpec, sharedNetwork: NetworkLease? = nil) {
        self.spec = spec
        self.sharedNetwork = sharedNetwork
    }
}
