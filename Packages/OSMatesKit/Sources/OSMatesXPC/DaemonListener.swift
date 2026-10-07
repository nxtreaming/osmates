import Dispatch
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import Synchronization
import XPC
import os

public final class DaemonListener: Sendable {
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
                let peer = Peer()
                let (decision, session) = request.accept(
                    incomingMessageHandler: { (message: XPCDictionary) -> XPCDictionary? in
                        router.handle(PendingReply(message: message), from: peer)
                        return nil
                    },
                    cancellationHandler: nil
                )
                peer.session.withLock { $0 = session }
                return decision
            }
        } catch {
            throw XPCTransportError.connectionFailed(String(describing: error))
        }
    }

    public func cancel() {
        listener.cancel()
    }
}

private final class Peer: Sendable {
    let session = Mutex<XPCSession?>(nil)

    var control: (any MachineControl)? {
        session.withLock { $0 }.map(XPCMachineControl.init)
    }
}

private struct Router: Sendable {
    let service: any VirtualMachineService
    let coordinator: any WorkerCoordinator
    let networkObject: DaemonListener.NetworkObjectProvider

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "xpc")

    func handle(_ pending: PendingReply, from peer: Peer) {
        let request: Result<DaemonRequest, any Error> = Result {
            try MessageEnvelope.decode(DaemonRequest.self, from: pending.message).body
        }
        Task {
            let (reply, attachment) = await respond(to: request, from: peer)
            do {
                pending.message.reply(try MessageEnvelope.encode(reply, attachment: attachment))
            } catch {
                Self.logger.error("Cannot encode a reply: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func respond(
        to request: Result<DaemonRequest, any Error>,
        from peer: Peer
    ) async -> (DaemonReply, xpc_object_t?) {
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
            case .screenshot(let id):
                return (.screenshot(try await service.screenshot(of: id)), nil)
            case .perform(let actions, let id):
                try await service.perform(actions, on: id)
                return (.done, nil)
            case .run(let command, let id):
                return (.commandResult(try await service.run(command, in: id)), nil)
            case .readFile(let path, let offset, let length, let id):
                return (.fileChunk(try await service.readFile(path, offset: offset, length: length, in: id)), nil)
            case .writeFile(let chunk, let id):
                try await service.writeFile(chunk, in: id)
                return (.done, nil)
            case .guestInfo(let id):
                return (.guestInfo(try await service.guestInfo(of: id)), nil)
            case .listImages:
                return (.images(try await service.images()), nil)
            case .createMachine(let request):
                return (.machine(try await service.createMachine(request)), nil)
            case .startMachine(let name):
                return (.virtualMachine(try await service.startMachine(named: name)), nil)
            case .deleteMachine(let name):
                try await service.deleteMachine(named: name)
                return (.done, nil)
            case .createSnapshot(let machine, let name, let includingMemory):
                let snapshot = try await service.createSnapshot(
                    of: machine, named: name, includingMemory: includingMemory)
                return (.snapshot(snapshot), nil)
            case .listSnapshots(let machine):
                return (.snapshots(try await service.snapshots(of: machine)), nil)
            case .revertSnapshot(let machine, let snapshot):
                return (.virtualMachine(try await service.revert(machine, to: snapshot)), nil)
            case .deleteSnapshot(let machine, let snapshot):
                try await service.deleteSnapshot(snapshot, of: machine)
                return (.done, nil)
            case .checkIn(let id, let worker):
                let assignment = try await coordinator.checkIn(id, worker: worker, control: try control(of: peer))
                return (.assignment(assignment), assignment.sharedNetwork.flatMap(networkObject))
            case .rejoin(let assignment, let state, let worker):
                let renewed = try await coordinator.rejoin(
                    assignment, state: state, worker: worker, control: try control(of: peer))
                return (.assignment(renewed), renewed.sharedNetwork.flatMap(networkObject))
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

extension Router {
    private func control(of peer: Peer) throws -> any MachineControl {
        guard let control = peer.control else { throw XPCTransportError.malformedMessage("the worker has no session") }
        return control
    }
}
