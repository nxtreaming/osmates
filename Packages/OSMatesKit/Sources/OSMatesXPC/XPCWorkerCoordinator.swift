import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import Synchronization

/// `WorkerCoordinator` for workers. It also keeps the system object behind the machine's shared-network lease,
/// which the worker's composition root hands to the virtualization adapter.
public final class XPCWorkerCoordinator: WorkerCoordinator {
    private let connection: DaemonConnection
    private let networkObjects = Mutex<[UUID: XPCObject]>([:])

    public init(connection: DaemonConnection) {
        self.connection = connection
    }

    /// Yields when the connection to `osmatesd` was lost; the worker should then `rejoin`.
    public var interruptions: AsyncStream<Void> {
        connection.interruptions
    }

    public func checkIn(_ id: VirtualMachineID, worker: Int32, control: any MachineControl) async throws
        -> MachineAssignment
    {
        await connection.handleRequests(with: Self.serving(control))
        return try await receiveAssignment(for: .checkIn(id, worker: worker), operation: "checkIn")
    }

    public func rejoin(
        _ assignment: MachineAssignment,
        state: VirtualMachineState,
        worker: Int32,
        control: any MachineControl
    ) async throws -> MachineAssignment {
        await connection.handleRequests(with: Self.serving(control))
        return try await receiveAssignment(
            for: .rejoin(assignment, state: state, worker: worker), operation: "rejoin")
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

    /// Answers the daemon's requests for the machine with `control`.
    private static func serving(_ control: any MachineControl) -> DaemonConnection.RequestHandler {
        { request in
            do {
                switch request {
                case .screenshot:
                    return .screenshot(try await control.screenshot())
                case .perform(let actions):
                    try await control.perform(actions)
                    return .done
                case .snapshot(let directory, let includingMemory):
                    try await control.snapshot(into: directory, includingMemory: includingMemory)
                    return .done
                }
            } catch let error as ServiceError {
                return .failure(error)
            } catch {
                return .failure(.controlFailed(String(describing: error)))
            }
        }
    }

    private func receiveAssignment(for request: DaemonRequest, operation: String) async throws -> MachineAssignment {
        let response = try await connection.send(request)
        guard case .assignment(let assignment) = response.reply else {
            throw XPCTransportError.unexpectedReply(operation)
        }
        guard let lease = assignment.sharedNetwork else { return assignment }
        guard let object = response.attachment else {
            throw XPCTransportError.malformedMessage("the assignment has a shared network but no network object")
        }
        // A worker runs one machine, so only the latest lease's network is still needed.
        networkObjects.withLock { $0 = [lease.id: object] }
        return assignment
    }
}
