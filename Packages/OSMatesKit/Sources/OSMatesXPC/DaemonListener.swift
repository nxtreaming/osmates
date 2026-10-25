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
        jobs: any JobService,
        coordinator: any WorkerCoordinator,
        networkObject: @escaping NetworkObjectProvider
    ) throws {
        let router = Router(service: service, jobs: jobs, coordinator: coordinator, networkObject: networkObject)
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
    let jobs: any JobService
    let coordinator: any WorkerCoordinator
    let networkObject: DaemonListener.NetworkObjectProvider

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "xpc")

    func handle(_ pending: PendingReply, from peer: Peer) {
        let request: Result<(DaemonRequest, HandedFile?), any Error> = Result {
            let (body, attachment) = try MessageEnvelope.decode(DaemonRequest.self, from: pending.message)
            return (body, try Self.handedFile(for: body, attachment: attachment))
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

    // Only a request that names a file carries one, as a descriptor (ADR-0047).
    private static func handedFile(for request: DaemonRequest, attachment: xpc_object_t?) throws -> HandedFile? {
        switch request {
        case .startJob(_, let name?), .inspectInstallationFile(_, let name):
            return try MessageEnvelope.handedFile(from: attachment, name: name)
        default:
            guard attachment == nil else {
                throw XPCTransportError.malformedMessage("the request carries an attachment it does not take")
            }
            return nil
        }
    }

    private func respond(
        to request: Result<(DaemonRequest, HandedFile?), any Error>,
        from peer: Peer
    ) async -> (DaemonReply, xpc_object_t?) {
        do {
            let (request, file) = try request.get()
            switch request {
            case .status:
                return (.status(try await service.status()), nil)
            case .start(let spec):
                return (.virtualMachine(try await service.start(spec)), nil)
            case .stop(let id, let force):
                try await service.stop(id, force: force)
                return (.done, nil)
            case .pause(let id):
                try await service.pause(id)
                return (.done, nil)
            case .resume(let id):
                try await service.resume(id)
                return (.done, nil)
            case .listVirtualMachines:
                return (.virtualMachines(try await service.virtualMachines()), nil)
            case .info(let machine):
                return (.info(try await service.info(of: machine)), nil)
            case .changeSetting(let change, let machine):
                return (.info(try await service.change(change, of: machine)), nil)
            case .screenshot(let id):
                return (.screenshot(try await service.screenshot(of: id)), nil)
            case .displayState(let id):
                return (.displayState(try await service.displayState(of: id)), nil)
            case .waitForDisplay(let id, let condition, let timeout):
                return (.displayWait(try await service.waitForDisplay(of: id, until: condition, timeout: timeout)), nil)
            case .perform(let actions, let id):
                try await service.perform(actions, on: id)
                return (.done, nil)
            case .resizeDisplay(let machine, let width, let height, let scale):
                let result = try await service.resizeDisplay(of: machine, width: width, height: height, scale: scale)
                return (.displayResize(result), nil)
            case .guest(let request, let id):
                return (.guest(try await service.guest(request, in: id)), nil)
            case .waitForGuestAgent(let id, let wait):
                return (.guestAgentWait(try await service.waitForGuestAgent(of: id, upTo: wait)), nil)
            case .signIn(let machine, let assumingLocked):
                return (.verification(try await service.signIn(machine, assumingLocked: assumingLocked)), nil)
            case .setPassword(let password, let machine):
                try await service.setPassword(password, of: machine)
                return (.done, nil)
            case .sshEndpoint(let machine, let user, let renewHostKey):
                let endpoint = try await service.sshEndpoint(of: machine, user: user, renewHostKey: renewHostKey)
                return (.sshEndpoint(endpoint), nil)
            case .listTemplates:
                return (.templates(try await service.templates()), nil)
            case .latestRestoreImage:
                return (.restoreImage(try await service.latestRestoreImage()), nil)
            case .library:
                return (.library(try await service.library()), nil)
            case .thumbnail(let id):
                return (.thumbnail(try await service.thumbnail(of: id)), nil)
            case .inspectInstallationFile(let template, _):
                guard let file else { throw XPCTransportError.malformedMessage("the request carries no file") }
                return (.installationFile(try await service.inspectInstallationFile(file, for: template)), nil)
            case .storageEstimate(let template, let diskSize, let info):
                let estimate = try await service.storageEstimate(template: template, diskSize: diskSize, file: info)
                return (.estimate(estimate), nil)
            case .cloneMachine(let request):
                return (.machine(try await service.cloneMachine(request)), nil)
            case .startMachine(let name, let opensWindow):
                return (.virtualMachine(try await service.startMachine(named: name, opensWindow: opensWindow)), nil)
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
            case .log(let source, let machine, let limit):
                return (.log(try await service.log(source, of: machine, limit: limit)), nil)
            case .events(let sequence, let machine, let wait):
                return (.events(try await service.events(after: sequence, of: machine, waiting: wait)), nil)
            case .startJob(let request, _):
                return (.job(try await jobs.startJob(request, media: file)), nil)
            case .job(let id, let wait):
                return (.job(try await jobs.job(id, waiting: wait)), nil)
            case .jobOutput(let id, let stream, let offset, let length, let wait):
                let chunk = try await jobs.jobOutput(id, stream: stream, at: offset, length: length, waiting: wait)
                return (.output(chunk), nil)
            case .cancelJob(let id):
                try await jobs.cancelJob(id)
                return (.done, nil)
            case .listJobs:
                return (.jobs(try await jobs.jobs()), nil)
            case .checkIn(let id, let worker):
                let assignment = try await coordinator.checkIn(id, worker: worker, control: try control(of: peer))
                return (.assignment(assignment), assignment.sharedNetwork.flatMap(networkObject))
            case .rejoin(let assignment, let state, let worker):
                let renewed = try await coordinator.rejoin(
                    assignment, state: state, worker: worker, control: try control(of: peer))
                return (.assignment(renewed), renewed.sharedNetwork.flatMap(networkObject))
            case .report(let state, let detail, let pauseReason, let shutdownWait, let id):
                try await coordinator.report(
                    state, detail: detail, pauseReason: pauseReason, shutdownWait: shutdownWait, for: id)
                return (.done, nil)
            case .reportProgress(let fraction, let id):
                try await coordinator.reportProgress(fraction, for: id)
                return (.done, nil)
            case .record(let event, let id):
                try await coordinator.record(event, for: id)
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
