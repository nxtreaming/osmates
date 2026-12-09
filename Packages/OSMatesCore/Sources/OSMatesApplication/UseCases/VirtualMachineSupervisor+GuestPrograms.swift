import Foundation
import OSMatesDomain

// Who asked for a revert, which the guest hears of; nil is the person.
public enum RevertContext {
    @TaskLocal public static var by: GuestNotice.Revert.Who?
}

// Called once the machine is saved before a program's revert, with whether a snapshot was taken first.
public typealias GuestAnswering = @Sendable (_ savedFirst: Bool) async -> Void

// Programs in the guest (ADR-0131).
extension VirtualMachineSupervisor {
    public func guestAsks(_ call: GuestHostCall, worker: Int32, for id: VirtualMachineID) async throws
        -> GuestHostAnswer?
    {
        guard let guestRequests else {
            throw ServiceError.invalidInput("This osmatesd takes no requests from programs in its machines.")
        }
        return try await guestRequests.ask(call, worker: worker, for: id)
    }

    // Taken only from the machine's current worker, as a report is (ADR-0078).
    public func isCurrentWorker(_ worker: Int32, of id: VirtualMachineID) -> Bool {
        records[id]?.isWorker(worker) == true
    }

    // In the machine's settings turn, so that a grant changed meanwhile is served after it, not overtaken (ADR-0160).
    public func credentialRoutes(gateway: IPAddress, worker: Int32, for id: VirtualMachineID) async throws
        -> CredentialRoutes?
    {
        guard let record = records[id], record.isWorker(worker), !record.status.state.isFinal else {
            throw ServiceError.unknownMachine(id)
        }
        guard let broker else { return nil }
        try Self.checkGateway(gateway)
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        guard records[id]?.isWorker(worker) == true else { throw ServiceError.unknownMachine(id) }
        // A spec file's machine holds no grants.
        guard let configuration = await library.machine(id: id) else { return nil }
        return try await broker.serve(configuration, gateway: gateway)
    }

    public func admitCredentialFlow(sourcePort: UInt16, host: CredentialHost, worker: Int32, for id: VirtualMachineID)
        async throws
    {
        guard let record = records[id], record.isWorker(worker), !record.status.state.isFinal, let broker else {
            throw ServiceError.unknownMachine(id)
        }
        try await broker.admit(sourcePort: sourcePort, host: host, machine: id)
    }

    // The worker ends a view when its socket closes, its input passes the bounds or the machine stops; a stop ends
    // what osmatesd still counts too, so the trail has each view's end once.
    public func remoteViewEnded(_ view: UUID, _ end: RemoteViewEnd, worker: Int32, for id: VirtualMachineID)
        async throws
    {
        guard let record = records[id], record.isWorker(worker) else { throw ServiceError.unknownMachine(id) }
        await recordViewEnd(view, of: id, name: record.status.name, end)
    }

    // The control of a machine whose worker a live change reaches: neither ended nor stopping.
    func liveControl(of id: VirtualMachineID) -> (any MachineControl)? {
        guard let record = records[id], !record.status.state.isFinal, record.status.state != .stopping else {
            return nil
        }
        return record.control
    }

    // The address the leaf names for its revocation list is one the guest reaches the Mac at.
    static func checkGateway(_ gateway: IPAddress) throws {
        guard gateway.isForwardable, !HostBoundary.isNever(gateway) else {
            throw ServiceError.invalidInput("\(gateway) is not an address a guest reaches the Mac at.")
        }
    }

    // What the broker reports: a leaf due for renewal is served again in the machine's settings turn, a timed grant's
    // end is recorded as any change is, and records go to the worker's egress log (ADR-0160 points 10 and 12).
    func take(_ notice: CredentialBroker.Notice) async {
        switch notice {
        case .routes(let id):
            await replanCredentialsInTurn(of: id)
        case .expired(let id, let credential):
            // After the change under way, which may be the grant itself.
            let turn = Turn(machine: id, kind: .settings)
            await waitForTurn(turn)
            let grant = await library.machine(id: id)?.grants.first { $0.credential == credential }
            endTurn(turn)
            guard let grant, grant.ended == nil, case .at(let end) = grant.expiry else { return }
            _ = try? await changeInTurn(
                .endCredential(credential, CredentialGrantEnd(at: end, reason: .expired)), of: id.description)
        case .records(let id, let records):
            try? await liveControl(of: id)?.noteEgress(records)
        }
    }

    // In the change's settings turn: the broker serves the plan the change leaves, and the running worker takes its
    // routes before the change is recorded; a failure brings the plan before it back.
    func applyCredential(
        _ change: MachineSettingChange, to configuration: MachineConfiguration, control: (any MachineControl)?
    ) async throws {
        guard let broker, let control else { return }
        var after = configuration
        change.apply(to: &after)
        do {
            let routes = try await broker.serve(after)
            try await answered(by: configuration.id, call: "the credential routes", within: Self.credentialRoutesAnswer)
            {
                try await control.setCredentialRoutes(routes)
            }
        } catch {
            await restoreCredentials(of: configuration, control: control)
            throw error
        }
    }

    static let credentialRoutesAnswer = Duration.seconds(10)

    func restoreCredentials(of configuration: MachineConfiguration, control: (any MachineControl)?) async {
        guard let broker, let control else { return }
        let routes = try? await broker.serve(configuration)
        try? await control.setCredentialRoutes(routes)
    }

    // After the change under way, from the configuration it leaves.
    func replanCredentialsInTurn(of id: VirtualMachineID) async {
        guard broker != nil, liveControl(of: id) != nil else { return }
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        guard let machine = await library.machine(id: id) else { return }
        await replanCredentials(of: machine)
    }

    // A policy change drops a host it no longer allows from the routes at once.
    func replanCredentials(of configuration: MachineConfiguration) async {
        guard let broker, let control = liveControl(of: configuration.id) else { return }
        let routes = try? await broker.serve(configuration)
        try? await control.setCredentialRoutes(routes)
    }

    public func isRestartingForGuest(_ id: VirtualMachineID) -> Bool {
        guestRestarts[id] != nil
    }

    // The session that holds the machine's lease, active or paused.
    public func leaseHolder(of id: VirtualMachineID) -> String? {
        currentLease(of: id)?.holder.displayName
    }

    // Running, and none of the supervisor's own work holds the machine.
    public func refuseUnlessRunningForGuest(_ machine: MachineConfiguration) throws {
        try refuseWhileBusy(machine.id, name: machine.name)
        try refuseDuringWorkspaceWork(machine)
        guard isActive(machine.id), records[machine.id]?.status.state == .running else {
            throw ServiceError.invalidInput(GuestHostWords.notRunning(machine.name))
        }
    }

    // The notice as the machine's worker hands it to the agent: stripped while programs in it may not ask.
    func guestNotice(for id: VirtualMachineID) async -> GuestNotice? {
        guard let machine = await library.machine(id: id), let notice = machine.guestNotice else { return nil }
        var allowed = false
        if !machine.isEphemeral {
            allowed = await access?.guestAllowed(on: id) ?? false
        }
        return notice.forGuest(allowed: allowed)
    }

    // config.json is read and written whole, as a setting change does in its turn.
    private func changeGuestNotice(of id: VirtualMachineID, _ change: @escaping @Sendable (GuestNotice) -> GuestNotice)
        async
    {
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        _ = try? await library.changeGuestNotice(of: id, change)
    }

    func noteGuestRevertBooted(of id: VirtualMachineID, because reason: String) async {
        await changeGuestNotice(of: id) { $0.revert?.booted == false ? $0.booted(because: reason) : $0 }
    }

    func cancelGuestRestart(_ id: VirtualMachineID) {
        guard guestRestarts.removeValue(forKey: id) != nil else { return }
        if records[id]?.spec.system == .macOS {
            releasePlace(of: id)
        }
    }

    // osmatesd's answer through the worker, waited for at most `wait`: the XPC request does not end when cancelled.
    public func answerGuest(
        _ call: GuestHostCallID, _ answer: GuestHostAnswer, on id: VirtualMachineID, within wait: Duration
    ) async -> Bool {
        guard let control = records[id]?.control else { return false }
        return (try? await withDeadline(wait) { try await control.answerGuest(call, answer) }) ?? false
    }

    // A guest's revert or restart waits here, so a caller on the Mac reads the exit of the program that asked (ADR-0131
    // point 10).
    public func waitForFollowedPrograms(of id: VirtualMachineID, upTo wait: Duration) async {
        let deadline = SuspendingClock.now + wait
        while let record = records[id], !record.followedPrograms.isEmpty, record.status.state != .stopping,
            !record.status.state.isFinal, SuspendingClock.now < deadline, !Task.isCancelled
        {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    // ADR-0079's revert with the save first under its own kind, and the answer between the save and the turn off.
    public func revertForGuest(
        _ machine: MachineConfiguration, to target: SnapshotRecord, answering: @escaping GuestAnswering
    ) async throws -> RevertResult {
        try await RevertContext.$by.withValue(.guest) {
            try await revert(machine, to: target, answering: answering)
        }
    }

    // Stop, then Start: a cold boot with the run's window and network choice, through the launch gate and the room
    // check, keeping a macOS machine's place. The stop has no bound, as Windows may install updates while it shuts
    // down. Throws why it was refused or why the start failed; a restart someone else's request cancelled after its
    // answer returns nil.
    public func restartForGuest(_ machine: MachineConfiguration, answering: @escaping @Sendable () async -> Void)
        async throws -> VirtualMachineStatus?
    {
        try refuseUnlessRunningForGuest(machine)
        return try await restart(machine, by: .guest(answering: answering))
    }

    // Who asked for a restart: the person, a program in the guest, which hears the notice and gets its answer before
    // the stop, or the machine's watchdog, which hears that its checks passed and whose stop has a bound (ADR-0158).
    public enum Restarter: Sendable {
        case person
        case guest(answering: @Sendable () async -> Void)
        case watchdog(accepted: @Sendable () async -> Void)
    }

    // The person's restart, which applies an allowlist to a run that took its network off for it (ADR-0086 decision
    // 16). A library machine only: one from a spec file starts again from its file.
    public func restart(named name: String) async throws -> VirtualMachineStatus {
        let (configuration, record) = try await lookUp(name)
        guard let configuration else {
            if record != nil {
                throw ServiceError.invalidInput(
                    "\(name) runs from a spec file, which OSMates does not restart: stop it and start it again from its "
                        + "file.")
            }
            throw ServiceError.noSuchMachine(name)
        }
        try refuseWhileBusy(configuration.id, name: configuration.name)
        try refuseDuringWorkspaceWork(configuration)
        guard isActive(configuration.id), let state = records[configuration.id]?.status.state,
            state == .running || state == .paused
        else { throw ServiceError.machineNotRunning(configuration.name) }
        guard let status = try await restart(configuration, by: .person) else {
            throw ServiceError.invalidInput("\(configuration.name)'s restart gave way to another request.")
        }
        return status
    }

    // `accepted` runs once the checks and the launch gate let the restart go, before its stop. Nil when another
    // request took the machine meanwhile (ADR-0158).
    public func restartForWatchdog(
        _ machine: MachineConfiguration, accepted: @escaping @Sendable () async -> Void
    ) async throws -> VirtualMachineStatus? {
        try refuseWhileBusy(machine.id, name: machine.name)
        try refuseDuringWorkspaceWork(machine)
        try refuseWhileUpdatingMacOS(machine)
        guard isActive(machine.id), records[machine.id]?.status.state == .running else {
            throw ServiceError.machineNotRunning(machine.name)
        }
        try await editions.require(.watchdog, .keep)
        return try await restart(machine, by: .watchdog(accepted: accepted))
    }

    // The fourth time in an hour: the restart's stop, and the machine stays stopped (ADR-0158).
    public func stopForWatchdog(_ machine: MachineConfiguration) async throws {
        try refuseWhileBusy(machine.id, name: machine.name)
        try await editions.require(.watchdog, .keep)
        try refuseWhileUpdatingMacOS(machine)
        guard isActive(machine.id), records[machine.id]?.status.state == .running else {
            throw ServiceError.machineNotRunning(machine.name)
        }
        cancelGuestRestart(machine.id)
        guard try await watchdogStop(machine.id, while: nil) else {
            throw ServiceError.controlFailed("\(machine.name) did not turn off.")
        }
    }

    // `vm stop`'s stop, forced once it outlasts stopTimeout, also when the worker does not take it. A Windows at work
    // on its shutdown is the worker's to end (ADR-0060 point 2), so the bound counts again from the end of each wait
    // the worker reports. Ends early when `token` no longer names the machine's restart; true when the machine ended.
    // It looks again every 200 ms of its clock, on which the bounds count.
    func watchdogStop(_ id: VirtualMachineID, while token: UUID?) async throws -> Bool {
        do {
            try await requestStop(id)
        } catch ServiceError.workerNotAnswering, ServiceError.controlFailed {}
        var forcesAt = now + timing.stopTimeout
        var forced: SuspendingClock.Instant?
        while !Task.isCancelled, token == nil || guestRestarts[id] == token {
            reapExitedWorkers()
            // A restart's start waits for the worker to exit too.
            if let record = records[id], record.status.state.isFinal,
                token == nil || record.status.workerProcessIdentifier.map({ !launcher.isRunning($0) }) ?? true
            {
                return true
            }
            if let forced {
                if now >= forced + timing.turnOffWait { break }
            } else if records[id]?.status.shutdownWait != nil {
                forcesAt = now + timing.stopTimeout
            } else if now >= forcesAt {
                try? await forceStop(id)
                forced = now
            }
            try? await timing.clock.sleep(for: .milliseconds(200))
        }
        return records[id]?.status.state.isFinal ?? true
    }

    private func restart(_ machine: MachineConfiguration, by restarter: Restarter) async throws
        -> VirtualMachineStatus?
    {
        try await gate.allowLaunch()
        guard let record = records[machine.id] else { throw ServiceError.unknownMachine(machine.id) }
        let token = UUID()
        let run = choice(of: record, for: machine)
        guestRestarts[machine.id] = token
        keptPlaces.insert(machine.id)
        defer {
            if guestRestarts[machine.id] == token {
                guestRestarts[machine.id] = nil
                releasePlace(of: machine.id)
            }
        }
        if case .guest(let answering) = restarter {
            await changeGuestNotice(of: machine.id) { $0.restarted(at: .now) }
            // A start, stop, suspend, revert or delete meanwhile cancels the restart, before its answer or after it.
            guard guestRestarts[machine.id] == token else {
                throw ServiceError.invalidInput(GuestHostWords.restartGaveWay(machine.name))
            }
            await answering()
        }
        let isWatchdog: Bool
        if case .watchdog(let accepted) = restarter {
            isWatchdog = true
            await accepted()
        } else {
            isWatchdog = false
        }
        guard guestRestarts[machine.id] == token else { return nil }
        // A guest whose agent stopped answering may not shut down, so the watchdog's stop has a bound.
        if isWatchdog {
            _ = try await watchdogStop(machine.id, while: token)
        } else {
            try await requestStop(machine.id)
            while guestRestarts[machine.id] == token {
                reapExitedWorkers()
                if let record = records[machine.id], record.status.state.isFinal,
                    record.status.workerProcessIdentifier.map({ !launcher.isRunning($0) }) ?? true
                {
                    break
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        guard guestRestarts[machine.id] == token else { return nil }
        // A guest that failed on its way down boots again for the watchdog.
        let ended = records[machine.id]?.status.state
        guard ended == .stopped || (isWatchdog && ended == .failed) else {
            throw ServiceError.invalidInput(
                "\(machine.name) did not shut down: it is \(records[machine.id]?.status.state.rawValue ?? "gone").")
        }
        guard let current = await library.machine(id: machine.id) else {
            throw ServiceError.noSuchMachine(machine.name)
        }
        try refuseWhileBusy(current.id, name: current.name)
        try await gate.allowLaunch()
        try await library.checkRoom(.start, for: current)
        return try await coldStart(current, options: run)
    }

    public func recordGuestEvent(_ event: VirtualMachineEvent.Kind, for id: VirtualMachineID, name: String) {
        append(event, for: id, name: name)
    }

    // A temporary machine and one started from a spec file have no programs to allow.
    public func libraryMachineForGuest(named name: String) async throws -> MachineConfiguration {
        let (configuration, record) = try await lookUp(name)
        guard let configuration, !configuration.isEphemeral else {
            if configuration == nil, record == nil { throw ServiceError.noSuchMachine(name) }
            throw ServiceError.invalidInput(GuestHostWords.notALibraryMachine)
        }
        return configuration
    }
}
