import Dispatch
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import XPC
import os

/// The daemon's side of XPC: decodes requests, calls the application, and replies. It accepts connections only
/// from processes signed by the daemon's own team.
public final class DaemonListener: Sendable {
    /// Supplies the XPC object to send with a shared-network lease.
    public typealias NetworkObjectProvider = @Sendable (NetworkLease) -> xpc_object_t?

    private let listener: XPCListener

    public init(
        machServiceName: String = DaemonContract.machServiceName,
        service: any VirtualMachineService,
        coordinator: any WorkerCoordinator,
        networkObject: @escaping NetworkObjectProvider
    ) throws {
        let router = Router(service: service, coordinator: coordinator, networkObject: networkObject)
        do {
            listener = try XPCListener(service: machServiceName, requirement: .isFromSameTeam()) { request in
                request.accept { (message: XPCDictionary) -> XPCDictionary? in
                    router.handle(PendingRequest(message: message))
                    return nil
                }
            }
        } catch {
            throw XPCTransportError.connectionFailed(String(describing: error))
        }
    }

    public func cancel() {
        listener.cancel()
    }
}

/// A received message whose reply is sent later, from the task that handles it.
private struct PendingRequest: @unchecked Sendable {
    // Sendable because the received dictionary is never mutated, and XPC allows a reply to be sent from any
    // thread with `XPCDictionary.reply(_:)`.
    let message: XPCDictionary
}

private struct Router: Sendable {
    let service: any VirtualMachineService
    let coordinator: any WorkerCoordinator
    let networkObject: DaemonListener.NetworkObjectProvider

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "xpc")

    func handle(_ pending: PendingRequest) {
        let request: Result<DaemonRequest, any Error> = Result {
            try MessageEnvelope.decode(DaemonRequest.self, from: pending.message).body
        }
        Task {
            let (reply, attachment) = await respond(to: request)
            do {
                pending.message.reply(try MessageEnvelope.encode(reply, attachment: attachment))
            } catch {
                Self.logger.error("Cannot encode a reply: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func respond(to request: Result<DaemonRequest, any Error>) async -> (DaemonReply, xpc_object_t?) {
        do {
            switch try request.get() {
            case .status:
                return (.status(try await service.status()), nil)
            case .start(let spec):
                return (.virtualMachine(try await service.start(spec)), nil)
            case .stop(let id):
                try await service.stop(id)
                return (.done, nil)
            case .listVirtualMachines:
                return (.virtualMachines(try await service.virtualMachines()), nil)
            case .checkIn(let id, let worker):
                let assignment = try await coordinator.checkIn(id, worker: worker)
                return (.assignment(assignment), assignment.sharedNetwork.flatMap(networkObject))
            case .report(let state, let detail, let id):
                try await coordinator.report(state, detail: detail, for: id)
                return (.done, nil)
            }
        } catch let error as ServiceError {
            return (.failure(error), nil)
        } catch {
            Self.logger.error("Rejected a request: \(String(describing: error), privacy: .public)")
            return (.rejected(String(describing: error)), nil)
        }
    }
}
