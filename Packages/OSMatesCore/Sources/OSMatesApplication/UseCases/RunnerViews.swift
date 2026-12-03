import Foundation
import OSMatesDomain

// A device's views of the machine in its worker: the socket, the picture and the view's input (ADR-0174).
struct RunnerView: Sendable {
    let session: RemoteViewSession
    let viewer: String
    let openedAt = ContinuousClock.now
    var queue = ViewInputQueue()
    // The item on its way to the machine, which the view's end cancels.
    var delivering: Task<Void, Never>?
    // Where the view last put the pointer, which its releases made here go to.
    var lastPoint: DisplayPoint?

    var caller: InputCaller { .view(session.id) }
}

extension VirtualMachineRunner {
    public static let maximumViews = 2

    // osmatesd checked the device and counted the views; the worker checks the machine again, since it may have
    // stopped meanwhile. The socket's other end goes back to osmatesd, which hands it to the helper.
    public func openView(_ view: UUID, viewer: String) async throws -> FileHandle {
        let name = machineName
        guard let viewChannels else {
            throw ServiceError.controlFailed("This worker makes no sockets for views.")
        }
        guard let machine, await machine.isRunning, state == .running || state == .paused else {
            throw ServiceError.remoteViewUnavailable(machine: name, reason: .notRunning)
        }
        guard assignment?.spec.display != nil else {
            throw ServiceError.remoteViewUnavailable(machine: name, reason: .noDisplay)
        }
        guard views[view] == nil, views.count < Self.maximumViews else {
            throw ServiceError.remoteViewUnavailable(machine: name, reason: .tooManyViews)
        }
        let source = try await machine.viewSource()
        let pair: (local: any ViewChannel, remote: FileHandle)
        do {
            pair = try viewChannels()
        } catch {
            throw ServiceError.controlFailed("A socket pair could not be made: \(error)")
        }
        let session = RemoteViewSession(id: view, gate: ViewInputGate(), channel: pair.local)
        session.mark()
        session.send(.lease(control.map { ControlSummary($0.lease) }))
        if let pointer = viewsAgentPointer {
            session.send(.agentPointer(pointer))
        }
        let picture: any ViewPicture
        do {
            picture = try await source.open(view) { [weak session] in session?.send($0) }
        } catch {
            session.close()
            throw error
        }
        session.attach(picture)
        views[view] = RunnerView(session: session, viewer: viewer)
        publishViewers()
        log("A view from \(viewer) opened (\(views.count) of \(Self.maximumViews))")
        Task { await session.markEvery() }
        Task { [weak self] in
            let end = await session.read { [weak self] received in await self?.receiveViewInput(view, received) }
            if let end {
                await self?.endView(view, end)
            }
        }
        return pair.remote
    }

    // At once and outside any input turn: the gate closes, so nothing of the view reaches the machine after this, its
    // waiting input goes and its item in flight stops; then, in the next input turn, what only it held goes up where it
    // last put the pointer (ADR-0174 point 12).
    func endView(_ view: UUID, _ end: RemoteViewEnd) async {
        guard let ended = views.removeValue(forKey: view) else { return }
        ended.session.gate.close()
        ended.delivering?.cancel()
        publishViewers()
        log("A view ended: \(end.rawValue)")
        let (id, worker, coordinator) = (id, worker, coordinator)
        Task {
            await ended.session.finish(end)
            try? await coordinator.remoteViewEnded(view, end, worker: worker, for: id)
            await self.letGoOfView(ended)
        }
    }

    // The machine stopped: every view ends with it.
    func endViews(_ end: RemoteViewEnd) async {
        for view in Array(views.keys) {
            await endView(view, end)
        }
    }

    // The lease each view shows, as the window does (ADR-0085).
    func showControlInViews() {
        let summary = control.map { ControlSummary($0.lease) }
        for view in views.values {
            view.session.send(.lease(summary))
        }
        if control.map({ $0.isPaused }) ?? true {
            sendAgentPointerToViews(nil)
        }
    }

    // From the cue the window's pointer takes, so a view's pointer is the window's (ADR-0085, ADR-0174).
    func showAgentPointerInViews(at point: DisplayPoint, of cue: AgentPointerCue) {
        guard control.map({ !$0.isPaused }) == true, let epoch = cue.epoch,
            ViewPoint.coordinates.contains(point.x), ViewPoint.coordinates.contains(point.y)
        else { return }
        sendAgentPointerToViews(ViewPoint(epoch: epoch, x: point.x, y: point.y))
    }

    private func sendAgentPointerToViews(_ point: ViewPoint?) {
        guard point != viewsAgentPointer else { return }
        viewsAgentPointer = point
        for view in views.values {
            view.session.send(.agentPointer(point))
        }
    }

    public var viewCount: Int { views.count }

    private func publishViewers() {
        let viewers = views.values.sorted { $0.openedAt < $1.openedAt }.map(\.viewer)
        publish { $0.viewers = viewers }
    }

    private func letGoOfView(_ view: RunnerView) async {
        await withInputTurn {
            shortcutKeys[view.caller] = nil
            let held = heldByCallers.end(view.caller)
            guard !held.isEmpty else { return }
            let place = view.lastPoint ?? pointer ?? DisplayPoint(x: 0, y: 0)
            for release in held.releases(at: place) {
                try? await send([await fitted(release)])
            }
        }
    }
}
