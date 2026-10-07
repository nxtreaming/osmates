import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import Synchronization

/// `WorkerCoordinator` for workers. It also keeps the system object behind each shared-network lease, which
/// the worker's composition root hands to the virtualization adapter.
public final class XPCWorkerCoordinator: WorkerCoordinator {
    private let connection: DaemonConnection
    private let networkObjects = Mutex<[UUID: XPCObject]>([:])

    public init(connection: DaemonConnection) {
        self.connection = connection
    }

    public func checkIn(_ id: VirtualMachineID, worker: Int32) async throws -> MachineAssignment {
        let response = try await connection.send(.checkIn(id, worker: worker))
        guard case .assignment(let assignment) = response.reply else {
            throw XPCTransportError.unexpectedReply("checkIn")
        }
        if let lease = assignment.sharedNetwork {
            guard let object = response.attachment else {
                throw XPCTransportError.malformedMessage("the assignment has a shared network but no network object")
            }
            networkObjects.withLock { $0[lease.id] = object }
        }
        return assignment
    }

    public func report(_ state: VirtualMachineState, detail: String?, for id: VirtualMachineID) async throws {
        guard case .done = try await connection.send(.report(state, detail: detail, machine: id)).reply else {
            throw XPCTransportError.unexpectedReply("report")
        }
    }

    /// The serialised network the daemon sent with the lease, for `vmnet_network_create_with_serialization`.
    public func networkObject(for lease: NetworkLease) -> XPCObject? {
        networkObjects.withLock { $0[lease.id] }
    }
}
