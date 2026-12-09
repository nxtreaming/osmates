import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import Synchronization

public final class XPCWorkerCoordinator: WorkerCoordinator, ForeignWorkerLink, LauncherCatalog {
    private let connection: DaemonConnection
    private let networkObjects = Mutex<[UUID: XPCObject]>([:])

    public init(connection: DaemonConnection) {
        self.connection = connection
    }

    public var interruptions: AsyncStream<Void> {
        connection.interruptions
    }

    public func checkIn(_ id: VirtualMachineID, worker: Int32, control: any MachineControl) async throws
        -> MachineAssignment
    {
        await connection.handleRequests(with: serving(control))
        return try await receiveAssignment(for: .checkIn(id, worker: worker), operation: "checkIn")
    }

    public func rejoin(
        _ assignment: MachineAssignment,
        state: VirtualMachineState,
        worker: Int32,
        control: any MachineControl
    ) async throws -> MachineAssignment {
        await connection.handleRequests(with: serving(control))
        return try await receiveAssignment(
            for: .rejoin(assignment, state: state, worker: worker), operation: "rejoin")
    }

    public func report(_ report: WorkerReport, for id: VirtualMachineID) async throws {
        guard case .done = try await connection.send(.report(report, machine: id)).reply else {
            throw XPCTransportError.unexpectedReply("report")
        }
    }

    public func reportProgress(_ fraction: Double, for id: VirtualMachineID) async throws {
        guard case .done = try await connection.send(.reportProgress(fraction, machine: id)).reply else {
            throw XPCTransportError.unexpectedReply("reportProgress")
        }
    }

    public func reportStep(_ step: CreationStep, worker: Int32, for id: VirtualMachineID) async throws {
        guard case .done = try await connection.send(.reportStep(step, worker: worker, machine: id)).reply else {
            throw XPCTransportError.unexpectedReply("reportStep")
        }
    }

    public func reportSetUp(_ notSet: MacOSLocale.NotSet, worker: Int32, for id: VirtualMachineID) async throws {
        guard case .done = try await connection.send(.reportSetUp(notSet, worker: worker, machine: id)).reply else {
            throw XPCTransportError.unexpectedReply("reportSetUp")
        }
    }

    public func networkObject(for lease: NetworkLease) -> XPCObject? {
        networkObjects.withLock { $0[lease.id] }
    }

    public func record(_ event: VirtualMachineEvent.Kind, for id: VirtualMachineID) async throws {
        guard case .done = try await connection.send(.record(event, machine: id)).reply else {
            throw XPCTransportError.unexpectedReply("record")
        }
    }

    public func guestAsks(_ call: GuestHostCall, worker: Int32, for id: VirtualMachineID) async throws
        -> GuestHostAnswer?
    {
        switch try await connection.send(.guestAsks(call, worker: worker, machine: id)).reply {
        case .guestAnswer(let answer): return answer
        case .failure(let error): throw error
        default: throw XPCTransportError.unexpectedReply("guestAsks")
        }
    }

    public func credentialRoutes(gateway: IPAddress, worker: Int32, for id: VirtualMachineID) async throws
        -> CredentialRoutes?
    {
        switch try await connection.send(.credentialRoutes(gateway: gateway, worker: worker, machine: id)).reply {
        case .credentialRoutes(let routes): return routes
        case .failure(let error): throw error
        default: throw XPCTransportError.unexpectedReply("credentialRoutes")
        }
    }

    public func admitCredentialFlow(sourcePort: UInt16, host: CredentialHost, worker: Int32, for id: VirtualMachineID)
        async throws
    {
        let request = DaemonRequest.admitCredentialFlow(sourcePort: sourcePort, host: host, worker: worker, machine: id)
        switch try await connection.send(request).reply {
        case .done: return
        case .failure(let error): throw error
        default: throw XPCTransportError.unexpectedReply("admitCredentialFlow")
        }
    }

    // Announces the machine to osmatesd of another build every 10 seconds and once more when it ended, and serves its
    // `end`, until the machine ends or osmatesd is of this worker's build again (ADR-0093 point 14).
    public func serveAsForeign(
        _ worker: @escaping @Sendable () async -> ForeignWorker, isRunning: @escaping @Sendable () async -> Bool,
        end: @escaping @Sendable (QuitWay) async throws -> Void
    ) async throws {
        await connection.handleEnd(with: end)
        let build = connection.build
        var announced = ContinuousClock.now - Self.announcement
        while await isRunning() {
            if ContinuousClock.now - announced >= Self.announcement {
                let daemon = try await announce(await worker())
                announced = .now
                guard daemon.build.signature != build else {
                    await connection.handleEnd(with: nil)
                    return
                }
            }
            try await Task.sleep(for: .seconds(1))
        }
        _ = try? await announce(await worker())
        await connection.handleEnd(with: nil)
    }

    static let announcement = Duration.seconds(10)

    private func announce(_ worker: ForeignWorker) async throws -> ServiceIdentity {
        try await connection.sendBootstrap(
            { XPCDictionaryBox(dictionary: BootstrapMessages.foreignWorker(worker)) }, BootstrapMessages.identityReply)
    }

    private func serving(_ control: any MachineControl) -> DaemonConnection.RequestHandler {
        { [self] request, attachment in
            do {
                // The new network's serialisation travels with the lease that names it (ADR-0078, amended 2026-12-08).
                if case .joinSharedNetwork(let join) = request, let lease = join.lease {
                    guard let attachment else {
                        throw XPCTransportError.malformedMessage("the join names a lease but carries no network object")
                    }
                    networkObjects.withLock { $0 = [lease.id: attachment] }
                }
                if case .openGuestStream(let port) = request {
                    let socket = try await control.openGuestStream(port: port)
                    // XPC holds a duplicate; this end closes with the handle.
                    return (.guestStream, XPCObject(try MessageEnvelope.attachment(for: socket)))
                }
                if case .openView(let view, let viewer) = request {
                    let socket = try await control.openView(view, viewer: viewer)
                    return (.view, XPCObject(try MessageEnvelope.attachment(for: socket)))
                }
                if case .seamlessEndpoint(let app, let opened) = request {
                    let endpoint = try await control.seamlessEndpoint(app: app, opened: opened)
                    return (.endpoint, XPCObject(try MessageEnvelope.attachment(for: endpoint)))
                }
                return (try await Self.reply(to: request, from: control), nil)
            } catch let error as ServiceError {
                return (.failure(error), nil)
            } catch {
                return (.failure(.controlFailed(String(describing: error))), nil)
            }
        }
    }

    static func reply(to request: WorkerRequest, from control: any MachineControl) async throws
        -> WorkerReply
    {
        switch request {
        case .screenshot(let maxPixelSize, let display):
            return .screenshot(try await control.screenshot(display: display, maxPixelSize: maxPixelSize))
        case .displayState(let display):
            return .displayState(try await control.displayState(display: display))
        case .waitForDisplay(let condition, let timeout, let display):
            return .displayWait(try await control.waitForDisplay(condition, timeout: timeout, display: display))
        case .perform(let actions, let caller, let origin, let frame):
            try await control.perform(actions, by: caller, origin: origin, frame: frame)
            return .done
        case .callerEnded(let caller):
            try await control.callerEnded(caller)
            return .done
        case .showWindow:
            try await control.showWindow()
            return .done
        case .beginControl(let state):
            return .controlBegan(pausedByPerson: try await control.beginControl(state))
        case .showControl(let state):
            try await control.showControl(state)
            return .done
        case .resizeDisplay(let display, let index):
            return .displayResize(try await control.resizeDisplay(display, on: index))
        case .snapshot(let directory, let includingMemory):
            return .snapshot(try await control.snapshot(into: directory, includingMemory: includingMemory))
        case .guest(let request):
            return .guest(try await control.guest(request))
        case .waitForAgent(let wait):
            return .guestAgentWait(try await control.waitForAgent(upTo: wait))
        case .agentStatus:
            return .agentStatus(await control.agentStatus())
        case .workerLog:
            return .log(try await control.workerLog())
        case .apply(let change):
            try await control.apply(change)
            return .done
        case .applyEgress(let policy, let revision):
            return .egressApplied(try await control.applyEgress(policy, over: revision))
        case .settleEgress:
            return .egressSettled(try await control.settleEgress())
        case .egressStatus:
            return .egressStatus(try await control.egressStatus())
        case .clipboardStatus:
            return .clipboardStatus(try await control.clipboardStatus())
        case .soundStatus:
            return .soundStatus(try await control.soundStatus())
        case .cameraStatus:
            return .cameraStatus(try await control.cameraStatus())
        case .startVideo(let file, let session, let limits):
            try await control.startVideo(into: file, session: session, limits: limits)
            return .done
        case .stopVideo(let session):
            return .video(try await control.stopVideo(session: session))
        case .shares:
            return .shares(try await control.shares())
        case .discDrives:
            return .discDrives(try await control.discDrives())
        case .usbDevices:
            return .usbDevices(try await control.usbDevices())
        case .attachUSB(let device):
            return .usbDeviceChange(try await control.attachUSB(device))
        case .detachUSB(let device):
            return .usbDeviceChange(try await control.detachUSB(device))
        case .activity:
            return .activity(try await control.activity())
        case .memory:
            return .memory(try await control.memory())
        case .displays:
            return .displays(try await control.machineDisplays())
        case .remountShares:
            return .shareMount(try await control.remountShares())
        case .pause:
            try await control.pause()
            return .done
        case .resume:
            try await control.resume()
            return .done
        case .powerOff:
            try await control.powerOff()
            return .done
        case .stop:
            try await control.stop()
            return .done
        case .suspend:
            return .suspended(try await control.suspend())
        case .suspendRefusal:
            return .suspendRefusal(try await control.suspendRefusal())
        case .forwards:
            return .forwards(try await control.forwards())
        case .openGuestStream:
            throw ServiceError.controlFailed("A stream to the guest goes with its socket.")
        case .openView:
            throw ServiceError.controlFailed("A view goes with its socket.")
        case .answerGuest(let id, let answer):
            return .delivered(try await control.answerGuest(id, answer))
        case .leaveSharedNetwork:
            try await control.leaveSharedNetwork()
            return .done
        case .joinSharedNetwork(let join):
            try await control.joinSharedNetwork(join)
            return .done
        case .setCredentialRoutes(let routes):
            try await control.setCredentialRoutes(routes)
            return .done
        case .noteEgress(let records):
            try await control.noteEgress(records)
            return .done
        case .setTrust(let request):
            return .trust(try await control.setTrust(request))
        case .bitLocker(let request):
            return .bitLocker(try await control.bitLocker(request))
        case .waitForWindowsBoot(let timeout):
            return .windowsBoot(try await control.waitForWindowsBoot(timeout: timeout))
        case .setSeamless(let on, let opening):
            return .seamless(try await control.setSeamless(on, opening: opening))
        case .seamlessState:
            return .seamless(try await control.seamlessState())
        case .seamlessEndpoint:
            throw ServiceError.controlFailed("An endpoint goes as the reply's attachment.")
        }
    }

    public func remoteViewEnded(_ view: UUID, _ end: RemoteViewEnd, worker: Int32, for id: VirtualMachineID)
        async throws
    {
        switch try await connection.send(.remoteViewEnded(view, end, worker: worker, machine: id)).reply {
        case .done: return
        case .failure(let error): throw error
        default: throw XPCTransportError.unexpectedReply("remoteViewEnded")
        }
    }

    public func launcherApps(_ apps: [GuestApp], digest: String, of machine: VirtualMachineID) async throws
        -> LauncherIconsWanted
    {
        switch try await connection.send(.launcherApps(machine: machine, apps: apps, digest: digest)).reply {
        case .launcherIconsWanted(let wanted): return wanted
        case .failure(let error): throw error
        default: throw XPCTransportError.unexpectedReply("launcherApps")
        }
    }

    public func launcherIcon(_ icon: String, pixels: Data, of machine: VirtualMachineID) async throws {
        switch try await connection.send(.launcherIcon(machine: machine, icon: icon, pixels: pixels)).reply {
        case .done: return
        case .failure(let error): throw error
        default: throw XPCTransportError.unexpectedReply("launcherIcon")
        }
    }

    public func openLauncher(of app: String, on machine: VirtualMachineID) async throws {
        switch try await connection.send(.openLauncher(machine: machine, app: app)).reply {
        case .done: return
        case .failure(let error): throw error
        default: throw XPCTransportError.unexpectedReply("openLauncher")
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
