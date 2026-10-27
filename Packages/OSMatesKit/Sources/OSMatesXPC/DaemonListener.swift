import Dispatch
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import Synchronization
import XPC
import os

public final class DaemonListener: Sendable {
    public typealias NetworkObjectProvider = @Sendable (NetworkLease) -> xpc_object_t?
    // Opens an agent's session for `osmates mcp`, whose requests then go to the services it returns (ADR-0077).
    public typealias AgentSessionOpener = @Sendable (AgentSessionHello) async throws -> Services

    // What one kind of caller reaches.
    public struct Services: Sendable {
        public var service: any VirtualMachineService
        public var jobs: any JobService
        public var access: any AgentAccessService
        // Input names the session's caller, so that what it holds goes up when the session ends (ADR-0074).
        public var sessions: any ClientSessions

        public init(
            service: any VirtualMachineService, jobs: any JobService, access: any AgentAccessService,
            sessions: any ClientSessions
        ) {
            self.service = service
            self.jobs = jobs
            self.access = access
            self.sessions = sessions
        }
    }

    private let listeners: [XPCListener]

    // One listener per program, each of which XPC holds to OSMates' team and that program's signing identifier, so a
    // session's role is the listener that took it (ADR-0077 point 1).
    public init(
        person: Services,
        coordinator: any WorkerCoordinator,
        openAgentSession: @escaping AgentSessionOpener,
        networkObject: @escaping NetworkObjectProvider
    ) throws {
        let router = Router(
            person: person, coordinator: coordinator, openAgentSession: openAgentSession, networkObject: networkObject)
        do {
            listeners = try PeerRole.allCases.map { role in
                try XPCListener(
                    service: role.machServiceName,
                    requirement: .isFromSameTeam(andMatchesSigningIdentifier: role.signingIdentifier)
                ) { request in
                    let peer = Peer(role: role, sessions: person.sessions)
                    let (decision, session) = request.accept(
                        incomingMessageHandler: { (message: XPCDictionary) -> XPCDictionary? in
                            router.handle(PendingReply(message: message), from: peer)
                            return nil
                        },
                        cancellationHandler: { _ in
                            Task { await peer.input.ended() }
                        }
                    )
                    peer.session.withLock { $0 = session }
                    return decision
                }
            }
        } catch {
            throw XPCTransportError.connectionFailed(String(describing: error))
        }
    }

    public func cancel() {
        for listener in listeners {
            listener.cancel()
        }
    }
}

final class Peer: Sendable {
    let role: PeerRole
    let session = Mutex<XPCSession?>(nil)
    private let received = Mutex(false)
    // Set by the session's first message when it opens an agent's session, and kept for the session's life.
    let agent = Mutex<DaemonListener.Services?>(nil)
    // The session's caller, whatever its role, and its input requests in flight (ADR-0074).
    let input: SessionInput

    init(role: PeerRole, sessions: any ClientSessions) {
        self.role = role
        input = SessionInput(sessions: sessions)
    }

    // True for the session's first message.
    func receive() -> Bool {
        received.withLock { received in
            defer { received = true }
            return !received
        }
    }

    var caller: DaemonCaller {
        agent.withLock { $0 } == nil ? DaemonCaller(role) : .agent
    }

    var control: (any MachineControl)? {
        session.withLock { $0 }.map(XPCMachineControl.init)
    }
}

struct Router: Sendable {
    let person: DaemonListener.Services
    let coordinator: any WorkerCoordinator
    let openAgentSession: DaemonListener.AgentSessionOpener
    let networkObject: DaemonListener.NetworkObjectProvider

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "xpc")

    func handle(_ pending: PendingReply, from peer: Peer) {
        let isFirst = peer.receive()
        let request: Result<(DaemonRequest, HandedFile?), any Error> = Result {
            let (body, attachment) = try MessageEnvelope.decode(DaemonRequest.self, from: pending.message)
            return (body, try Self.handedFile(for: body, attachment: attachment))
        }
        // Counted here, before the task: nothing orders the task against the session's end.
        let isInput = if case .success((.perform, _)) = request { true } else { false }
        if isInput {
            peer.input.began()
        }
        Task {
            let (reply, attachment) = await respond(to: request, from: peer, isFirst: isFirst)
            do {
                pending.message.reply(try MessageEnvelope.encode(reply, attachment: attachment))
            } catch {
                Self.logger.error("Cannot encode a reply: \(String(describing: error), privacy: .public)")
            }
            if isInput {
                await peer.input.replied()
            }
        }
    }

    // Only a request that names a file carries one, as a descriptor (ADR-0047).
    private static func handedFile(for request: DaemonRequest, attachment: xpc_object_t?) throws -> HandedFile? {
        switch request {
        case .startJob(_, let name?), .inspectInstallationFile(_, let name), .inspectDiskImage(let name):
            return try MessageEnvelope.handedFile(from: attachment, name: name)
        default:
            guard attachment == nil else {
                throw XPCTransportError.malformedMessage("the request carries an attachment it does not take")
            }
            return nil
        }
    }

    func respond(
        to request: Result<(DaemonRequest, HandedFile?), any Error>,
        from peer: Peer, isFirst: Bool
    ) async -> (DaemonReply, xpc_object_t?) {
        do {
            let (request, file) = try request.get()
            let caller = peer.caller
            guard request.allowedCallers.contains(caller) else { throw Self.refusal(of: request, by: caller) }
            if case .openAgentSession(let hello) = request {
                guard isFirst else {
                    throw ServiceError.invalidInput("An agent's session opens with the connection's first message.")
                }
                let services = try await openAgentSession(hello)
                peer.agent.withLock { $0 = services }
                return (.done, nil)
            }
            let services = peer.agent.withLock { $0 } ?? person
            let (service, jobs, access) = (services.service, services.jobs, services.access)
            switch request {
            case .status:
                return (.status(try await service.status()), nil)
            case .start(let spec):
                return (.virtualMachine(try await service.start(spec)), nil)
            case .stop(let id, let force, let workspace, let discardingMemory):
                let diff = try await service.stop(
                    id, force: force, workspace: workspace, discardingMemory: discardingMemory)
                return (.stopped(workspaceDiff: diff), nil)
            case .suspendMachine(let name):
                return (.virtualMachine(try await service.suspendMachine(named: name)), nil)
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
            case .remountShares(let machine):
                return (.shareMount(try await service.remountShares(of: machine)), nil)
            case .screenshot(let id):
                return (.screenshot(try await service.screenshot(of: id)), nil)
            case .displayState(let id):
                return (.displayState(try await service.displayState(of: id)), nil)
            case .waitForDisplay(let id, let condition, let timeout):
                return (.displayWait(try await service.waitForDisplay(of: id, until: condition, timeout: timeout)), nil)
            case .perform(let actions, let id):
                try await services.sessions.perform(actions, on: id, by: peer.input.caller)
                return (.done, nil)
            case .showWindow(let id):
                try await service.showWindow(of: id)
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
            case .openGuestStream(let machine, let port):
                // XPC sends a duplicate; osmatesd's copy closes with the handle once the reply is made.
                let socket = try await service.openGuestStream(of: machine, port: port)
                return (.guestStream, try MessageEnvelope.attachment(for: socket))
            case .changeForwards(let machine, let add, let remove):
                return (.forwards(try await service.changeForwards(of: machine, adding: add, removing: remove)), nil)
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
            case .inspectDiskImage:
                guard let file else { throw XPCTransportError.malformedMessage("the request carries no file") }
                return (.diskImage(try await service.inspectDiskImage(file)), nil)
            case .offeredChecksum(let url):
                return (.offeredChecksum(try await service.offeredChecksum(for: url)), nil)
            case .storageEstimate(let template, let diskSize, let info, let imageURL, let image):
                let estimate = try await service.storageEstimate(
                    template: template, diskSize: diskSize, file: info, imageURL: imageURL, image: image)
                return (.estimate(estimate), nil)
            case .cloneMachine(let request):
                return (.machine(try await service.cloneMachine(request)), nil)
            case .startMachine(let name, let options):
                return (.virtualMachine(try await service.startMachine(named: name, options: options)), nil)
            case .deleteMachine(let name):
                try await service.deleteMachine(named: name)
                return (.done, nil)
            case .createSnapshot(let machine, let name, let includingMemory):
                let snapshot = try await service.createSnapshot(
                    of: machine, named: name, includingMemory: includingMemory)
                return (.snapshot(snapshot), nil)
            case .listSnapshots(let machine, let includingReclaimableBytes):
                let snapshots = try await service.snapshots(
                    of: machine, includingReclaimableBytes: includingReclaimableBytes)
                return (.snapshots(snapshots), nil)
            case .revertSnapshot(let machine, let snapshot):
                return (.reverted(try await service.revert(machine, to: snapshot)), nil)
            case .deleteSnapshot(let machine, let snapshot):
                try await service.deleteSnapshot(snapshot, of: machine)
                return (.done, nil)
            case .editSnapshot(let machine, let snapshot, let edit):
                return (.snapshot(try await service.editSnapshot(snapshot, of: machine, edit)), nil)
            case .snapshotScreen(let machine, let snapshot):
                return (.screen(try await service.snapshotScreen(snapshot, of: machine)), nil)
            case .resourceLimits(let machine):
                return (.resourceLimits(try await service.resourceLimits(of: machine)), nil)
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
            case .report(let report, let id):
                try await coordinator.report(report, for: id)
                return (.done, nil)
            case .reportProgress(let fraction, let id):
                try await coordinator.reportProgress(fraction, for: id)
                return (.done, nil)
            case .reportStep(let step, let worker, let id):
                try await coordinator.reportStep(step, worker: worker, for: id)
                return (.done, nil)
            case .record(let event, let id):
                try await coordinator.record(event, for: id)
                return (.done, nil)
            case .openAgentSession:
                return (.done, nil)
            case .machineAccess:
                return (.access(try await access.machineAccess()), nil)
            case .acquireControl(let machine, let minutes, let wait):
                return (.lease(try await service.acquireControl(of: machine, minutes: minutes, waiting: wait)), nil)
            case .releaseControl(let machine):
                try await service.releaseControl(of: machine)
                return (.done, nil)
            case .personControl(let change, let machine):
                return (.lease(try await service.control(change, of: machine)), nil)
            case .undoAgentSession(let machine):
                return (.reverted(try await service.undoAgentSession(of: machine)), nil)
            case .approvals(let sequence, let wait):
                return (.approvals(try await access.approvals(after: sequence, waiting: wait)), nil)
            case .answerApproval(let id, let answer):
                try await access.answer(id, with: answer)
                return (.done, nil)
            case .waitForApproval(let id, let wait):
                return (.approvalOutcome(try await access.waitForApproval(id, waiting: wait)), nil)
            case .permissions:
                return (.permissions(try await access.permissions()), nil)
            case .grant(let request):
                return (.grant(try await access.grant(request)), nil)
            case .revoke(let request):
                return (.count(try await access.revoke(request)), nil)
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
    // An agent's session is told what it may not do; anything else is a program that should not have asked.
    static func refusal(of request: DaemonRequest, by caller: DaemonCaller) -> ServiceError {
        let name = Mirror(reflecting: request).children.first?.label ?? String(describing: request)
        guard caller == .agent else {
            return .invalidInput("osmatesd does not take \(name) from the \(caller.rawValue).")
        }
        return .notPermitted(PermissionDenial(operation: name, reason: .personOnly))
    }

    private func control(of peer: Peer) throws -> any MachineControl {
        guard let control = peer.control else { throw XPCTransportError.malformedMessage("the worker has no session") }
        return control
    }
}
