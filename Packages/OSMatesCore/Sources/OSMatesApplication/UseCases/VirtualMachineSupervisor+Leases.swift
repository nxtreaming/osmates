import Foundation
import OSMatesDomain

// Agents' leases (ADR-0077).
extension VirtualMachineSupervisor {
    static let leaseCheck = Duration.seconds(1)

    // A request that names the machine by its identifier reads its configuration alone (ADR-0074 point 14).
    public func facts(of id: VirtualMachineID) async throws -> MachineFacts {
        if let configuration = await library.machine(id: id) {
            return MachineFacts(configuration)
        }
        guard let record = records[id] else { throw ServiceError.noSuchMachine(id.description) }
        return MachineFacts(record.spec)
    }

    // The library's machine, else one started from a spec file; only a delete's question counts its snapshots.
    public func facts(of name: String, countingSnapshots: Bool = false) async throws -> MachineFacts {
        let (configuration, record) = try await lookUp(name)
        if let configuration {
            let count = countingSnapshots ? (try? await library.snapshots(of: configuration).count) ?? 0 : 0
            return MachineFacts(configuration, snapshotCount: count)
        }
        guard let record else { throw ServiceError.noSuchMachine(name) }
        return MachineFacts(record.spec)
    }

    // Takes or renews the machine's lease for an agent's session, waiting up to `wait` for another session's to end.
    // A session's first lease of a library machine starts with a snapshot of its disks, which nothing changes before
    // it is taken; a lease that starts within 30 seconds of the person's input in the window starts paused. None is
    // taken or renewed while the machine's run records the Mac's microphone, or its saved memory would (ADR-0144).
    public func takeControl(
        of id: VirtualMachineID, for holder: LeaseHolder, minutes: Int? = nil, waiting wait: Duration = .zero,
        takingSnapshot: Bool = true
    ) async throws -> MachineLease {
        if let minutes, !MachineLease.minutes.contains(minutes) {
            throw ServiceError.invalidInput(
                "A lease lasts \(MachineLease.minutes.lowerBound) to \(MachineLease.minutes.upperBound) minutes.")
        }
        let deadline = ContinuousClock.now + wait
        while true {
            if let start = leaseStarts[id] {
                _ = try? await start.value
            }
            let suspendedRecording = await recordingSuspension(of: id)
            expireLeases()
            if let refused = recordingMachine(id, suspended: suspendedRecording) {
                throw ServiceError.controlRefusedForMicrophone(machine: refused)
            }
            // After the loop's last wait, so that no lease starts between an undo's check and its revert.
            if undoing.contains(id), leases.lease(of: id)?.holder.session != holder.session {
                throw ServiceError.machineBeingReverted(name(of: id))
            }
            let acquisition: LeaseBook.Acquisition
            do {
                acquisition = try leases.acquire(id, by: holder, minutes: minutes, at: .now)
            } catch {
                switch error {
                case .held(let lease):
                    guard ContinuousClock.now < deadline else {
                        throw ServiceError.controlHeld(by: lease.holder.displayName, until: lease.expiresAt)
                    }
                    try await Task.sleep(for: .milliseconds(200))
                    continue
                case .paused(let lease):
                    throw ServiceError.controlPausedByPerson(
                        machine: name(of: id), since: lease.pausedSince ?? .now, interruptedInput: false)
                case .notHeld:
                    throw ServiceError.unknownMachine(id)
                }
            }
            switch acquisition {
            case .renewed(let lease):
                return lease
            case .taken(let lease):
                let start = Task { try await self.begin(lease, takingSnapshot: takingSnapshot) }
                leaseStarts[id] = start
                defer {
                    if leaseStarts[id] == start {
                        leaseStarts[id] = nil
                    }
                }
                return try await start.value
            }
        }
    }

    // The name of a machine whose run records the Mac's microphone, or which restores memory that does: its record's,
    // or the suspended machine's that `suspended` names.
    private func recordingMachine(_ id: VirtualMachineID, suspended: String?) -> String? {
        if recordingRestores.contains(id) { return name(of: id) }
        if let record = records[id], !record.status.state.isFinal {
            return record.spec.frameworkSound?.records == true ? record.status.name : nil
        }
        return suspended
    }

    // The name of a stopped machine whose suspension resumes a run that records the Mac's microphone: a library
    // machine's, or a spec file's while osmatesd keeps its record.
    private func recordingSuspension(of id: VirtualMachineID) async -> String? {
        guard !isActive(id) else { return nil }
        if let machine = await library.machine(id: id) {
            guard machine.takesSound, machine.engine == .virtualization,
                await library.suspension(of: machine)?.suspension?.frameworkSound?.records == true
            else { return nil }
            return machine.name
        }
        guard let record = records[id], let place = suspensionPlace(ofEnded: id),
            suspensions?.held(at: place)?.suspension?.frameworkSound?.records == true
        else { return nil }
        return record.status.name
    }

    // A lease that ends or is paused while it starts does not act (ADR-0074 point 15).
    private func begin(_ lease: MachineLease, takingSnapshot: Bool) async throws -> MachineLease {
        let id = lease.machine
        watchSession(lease.holder.session)
        let machine = await library.machine(id: id)
        let canUndo: Bool
        do {
            canUndo = try await sessionSnapshot(of: machine, for: lease, taking: takingSnapshot)
        } catch {
            if holds(lease) {
                _ = leases.end(id, because: .released)
            }
            throw error
        }
        try await refuseUnlessHeld(lease)
        append(.controlStarted(holder: lease.holder.displayName), for: id, name: name(of: id))
        // A pause during the snapshot was logged before this start, so the log says it again after.
        if let paused = leases.lease(of: id), paused.pausedSince != nil {
            append(.controlPaused(holder: paused.holder.displayName), for: id, name: name(of: id))
        }
        startLeaseWatch()
        let control = records[id]?.status.state.showsScreen == true ? records[id]?.control : nil
        if let control {
            // The book's lease, which a pause during the snapshot changed.
            let state = ControlState(
                leases.lease(of: id) ?? lease, canUndo: canUndo, recorded: (machine?.recording ?? .off) != .off)
            let recent = await queueControl(id) { (try? await control.beginControl(state)) ?? false }.value
            if recent, holds(lease), let paused = leases.pause(id, at: .now) {
                append(.controlPaused(holder: paused.holder.displayName), for: id, name: name(of: id))
                await showControl(on: id)
            }
        }
        try await refuseUnlessHeld(lease)
        let started = leases.lease(of: id) ?? lease
        if let since = started.pausedSince {
            throw ServiceError.controlPausedByPerson(machine: name(of: id), since: since, interruptedInput: false)
        }
        // A recorded machine's lease starts with a screen, before the request that took it acts (ADR-0101 point 5).
        await recording?.leaseStarted(started, screen: control != nil)
        try await refuseUnlessHeld(lease)
        return leases.lease(of: id) ?? lease
    }

    // A pause or a renewal changes the lease, not whose turn it is.
    private static func sameTurn(_ lease: MachineLease?, _ other: MachineLease) -> Bool {
        lease?.holder.session == other.holder.session && lease?.acquiredAt == other.acquiredAt
    }

    private func holds(_ lease: MachineLease) -> Bool {
        Self.sameTurn(leases.lease(of: lease.machine), lease)
    }

    // The lease's end may have marked the session's snapshots before the start wrote its own (ADR-0074 point 15).
    private func refuseUnlessHeld(_ lease: MachineLease) async throws {
        guard !holds(lease) else { return }
        let id = lease.machine
        let end = leases.lastEnd(of: id).flatMap { Self.sameTurn($0.lease, lease) ? $0.reason : nil }
        switch end {
        case .sessionEnded:
            await sessionExited(lease.holder.session)
        case .endedByPerson, .undone, .machineDeleted:
            await markSessionEnded(lease.holder.session, on: [id])
        case .released, .expired, nil:
            break
        }
        throw ServiceError.controlEnded(machine: name(of: id), interruptedInput: false)
    }

    // A machine that is starting is waited for within the call's 30 seconds; after that the call says so (ADR-0031).
    private func sessionSnapshot(of machine: MachineConfiguration?, for lease: MachineLease, taking: Bool) async throws
        -> Bool
    {
        guard let machine else { return false }
        let holder = lease.holder
        let snapshots = taking ? try await library.snapshots(of: machine) : (try? await library.snapshots(of: machine))
        let latest = snapshots?.last { $0.session != nil }?.session
        guard taking, LeaseBook.needsSnapshot(for: holder, latest: latest) else { return latest != nil }
        let id = machine.id
        if records[id]?.status.state == .starting {
            _ = try? await startedMachine(id, allowingPaused: true)
            if records[id]?.status.state == .starting { throw ServiceError.workerNotReady(id) }
        }
        // A lease that already ended, as a killed session's late first request, would leave Undo its snapshot.
        try await refuseUnlessHeld(lease)
        let mark = AgentSessionMark(
            clientKey: holder.clientKey, clientName: holder.name, session: holder.session, startedAt: .now)
        _ = try await takeSnapshot(of: machine, origin: .agentSession(mark), includingMemory: false)
        sessionMachines[holder.session, default: []].insert(id)
        await library.trimSessionSnapshots(of: machine)
        return true
    }

    public func renewControl(of id: VirtualMachineID, by session: AgentSessionID) {
        expireLeases()
        leases.renew(id, by: session, at: .now)
    }

    public func releaseControl(of id: VirtualMachineID, by session: AgentSessionID) async throws {
        expireLeases()
        let lease: MachineLease
        do {
            lease = try leases.release(id, by: session)
        } catch {
            throw ServiceError.invalidInput("This session does not hold the lease of \(name(of: id)).")
        }
        append(.controlEnded(holder: lease.holder.displayName, reason: .released), for: id, name: name(of: id))
        await showControl(on: id)
    }

    // The person used the window, or paused the agent from the app or the CLI.
    func pauseControl(of id: VirtualMachineID, at time: Date = .now) async {
        expireLeases()
        guard let lease = leases.pause(id, at: time) else { return }
        append(.controlPaused(holder: lease.holder.displayName), for: id, name: name(of: id))
        await showControl(on: id)
    }

    // End Session and Undo: the lease ends, the session's snapshots end with it, and every client asks the person
    // again before it uses the machine.
    func endSession(on id: VirtualMachineID, because reason: LeaseEnd) async {
        let lease = leases.end(id, because: reason)
        let machine = await library.machine(id: id)
        if let lease {
            append(.controlEnded(holder: lease.holder.displayName, reason: reason), for: id, name: name(of: id))
            await showControl(on: id)
            await markSessionEnded(lease.holder.session, on: [id])
        }
        try? await access?.sessionEnded(on: id, holder: lease?.holder.session, creator: machine?.creator)
    }

    // The book's lease once the reads are done, so a change during them is not undone.
    func showControl(on id: VirtualMachineID) async {
        guard let control = records[id]?.control, records[id]?.status.state.isFinal == false else { return }
        var shown: (canUndo: Bool, recorded: Bool)?
        if leases.lease(of: id) != nil {
            let machine = await library.machine(id: id)
            shown = (await canUndo(machine), (machine?.recording ?? .off) != .off)
        }
        let state = leases.lease(of: id).map { lease in
            ControlState(
                lease, canUndo: shown?.canUndo ?? false, discardsOnReturn: keptForThePerson.contains(id),
                recorded: shown?.recorded ?? false)
        }
        await queueControl(id) { try? await control.showControl(state) }.value
    }

    // A start that loses its lease to the machine's deletion still fails, with no end to read.
    func forgetControl(of id: VirtualMachineID) {
        controlMessages[id] = nil
        leases.forgetEnd(of: id)
    }

    // Synchronous, so messages queue in the order osmatesd decided them; the worker sets its copy before it answers.
    @discardableResult
    private func queueControl<Answer: Sendable>(
        _ id: VirtualMachineID, _ send: @escaping @Sendable () async -> Answer
    ) -> Task<Answer, Never> {
        let previous = controlMessages[id]
        let message = Task {
            await previous?.value
            return await send()
        }
        controlMessages[id] = Task { _ = await message.value }
        return message
    }

    func currentLease(of id: VirtualMachineID) -> MachineLease? {
        expireLeases()
        return leases.lease(of: id)
    }

    // A recording's video: the worker of a machine that runs, or, to end one, a worker whatever its machine's state, as
    // one whose machine just stopped (ADR-0101 point 13).
    func videoWorker(of id: VirtualMachineID, running: Bool) -> (any MachineControl)? {
        reapExitedWorkers()
        guard foreignRefusal(id) == nil, let record = records[id], let control = record.control else { return nil }
        guard !running || record.status.state == .running || record.status.state == .paused else { return nil }
        return control
    }

    func answeredVideo<Result: Sendable>(
        by id: VirtualMachineID, call: String, _ operation: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        try await answered(by: id, call: call, within: timing.quickAnswer, operation)
    }

    func libraryMachine(_ machine: AuditMachine) async -> MachineConfiguration? {
        if let id = machine.id, let found = await library.machine(id: id) {
            return found
        }
        guard let name = machine.name else { return nil }
        return try? await library.machines().first { Self.names($0.id, $0.name, name) }
    }

    private func canUndo(_ machine: MachineConfiguration?) async -> Bool {
        guard let machine else { return false }
        return (try? await library.snapshots(of: machine).contains { $0.session != nil }) ?? false
    }

    func name(of id: VirtualMachineID) -> String {
        records[id]?.status.name ?? events.last { $0.machine == id }?.name ?? id.description
    }

    func expireLeases() {
        for lease in leases.expire(at: timing.leaseTime()) {
            append(
                .controlEnded(holder: lease.holder.displayName, reason: .expired), for: lease.machine,
                name: name(of: lease.machine))
            if let control = records[lease.machine]?.control {
                queueControl(lease.machine) { try? await control.showControl(nil) }
            }
        }
    }

    private func startLeaseWatch() {
        guard leaseWatch == nil else { return }
        let clock = timing.leaseWatchClock
        leaseWatch = Task { [weak self] in
            while let self, await self.checkLeases() {
                try? await clock.sleep(for: Self.leaseCheck)
            }
        }
    }

    private func checkLeases() -> Bool {
        expireLeases()
        guard leases.leases.isEmpty else { return true }
        leaseWatch = nil
        return false
    }

    // MARK: Sessions

    // A process's session ends with it; a remote one when osmatesd ends it (ADR-0150 point 9).
    private func watchSession(_ session: AgentSessionID) {
        guard sessionMachines[session] == nil else { return }
        sessionMachines[session] = []
        guard let process = session.process else { return }
        processes.watch(process) { [weak self] in
            Task { await self?.sessionExited(session) }
        }
    }

    // An agent's session that ended without a process exiting: its leases end with it.
    public func agentSessionEnded(_ session: AgentSessionID) async {
        guard sessionMachines[session] != nil || leases.leases.values.contains(where: { $0.holder.session == session })
        else { return }
        await sessionExited(session)
    }

    private func sessionExited(_ session: AgentSessionID) async {
        for lease in leases.sessionEnded(session) {
            append(
                .controlEnded(holder: lease.holder.displayName, reason: .sessionEnded), for: lease.machine,
                name: name(of: lease.machine))
            await showControl(on: lease.machine)
        }
        await markSessionEnded(session, on: sessionMachines.removeValue(forKey: session) ?? [])
    }

    func markSessionEnded(_ session: AgentSessionID, on machines: Set<VirtualMachineID>) async {
        let now = Date.now
        for machine in (try? await library.machines()) ?? [] where machines.contains(machine.id) {
            let turn = Turn(machine: machine.id, kind: .manifests)
            await waitForTurn(turn)
            defer { endTurn(turn) }
            var ended = false
            for var snapshot in (try? await library.snapshots(of: machine)) ?? []
            where snapshot.session?.session == session && snapshot.session?.isLive == true {
                snapshot.session?.endedAt = now
                if (try? await library.updateSnapshot(snapshot, of: machine)) != nil {
                    ended = true
                }
            }
            if ended {
                append(.snapshotsChanged, for: machine.id, name: machine.name)
            }
        }
    }

    // A remote holder from the osmatesd before waits 2 minutes for the next helper (ADR-0150 point 9).
    private func isAlive(_ session: AgentSessionID, clientKey: String) -> Bool {
        switch session {
        case .process(let process):
            return processes.owner(process.processIdentifier) == process
        case .remote(let id):
            if let keepRemote {
                Task { await keepRemote(id, clientKey) }
            } else {
                foundRemote.append((id, clientKey))
            }
            return true
        }
    }

    // Remote's sessions, which learn of the remote holders a restarted osmatesd found, those found before it came too.
    public func keepRemoteSessions(with keep: @escaping @Sendable (RemoteSessionID, String) async -> Void) async {
        keepRemote = keep
        let found = foundRemote
        foundRemote = []
        for (id, clientKey) in found {
            await keep(id, clientKey)
        }
    }

    // A restarted osmatesd ends the sessions whose process is gone, and watches the others (ADR-0010).
    func endSessionsWithoutProcess(in machines: [MachineConfiguration]) async {
        for machine in machines {
            for snapshot in (try? await library.snapshots(of: machine)) ?? [] {
                guard let mark = snapshot.session, mark.isLive else { continue }
                if isAlive(mark.session, clientKey: mark.clientKey) {
                    watchSession(mark.session)
                    sessionMachines[mark.session, default: []].insert(machine.id)
                } else {
                    await markSessionEnded(mark.session, on: [machine.id])
                }
            }
        }
    }

    // The lease a worker showed outlives a restart while its session's process runs, and a clone kept for the person
    // stays so.
    func adoptControl(of assignment: MachineAssignment) async {
        if assignment.keptForThePerson {
            keptForThePerson.insert(assignment.spec.id)
        }
        guard let lease = assignment.control else { return }
        guard leases.adopt(lease, holderAlive: isAlive(lease.holder.session, clientKey: lease.holder.clientKey))
        else { return }
        watchSession(lease.holder.session)
        startLeaseWatch()
    }

    func withControl(_ assignment: MachineAssignment) async -> MachineAssignment {
        var assignment = assignment
        expireLeases()
        assignment.control = leases.lease(of: assignment.spec.id)
        assignment.canUndo = await canUndo(library.machine(id: assignment.spec.id))
        assignment.keptForThePerson = keptForThePerson.contains(assignment.spec.id)
        assignment.guestNotice = await guestNotice(for: assignment.spec.id)
        return assignment
    }

    // MARK: The person

    public func control(_ change: PersonControl, of name: String) async throws -> MachineLease? {
        let id = try await facts(of: name).id
        expireLeases()
        guard let lease = leases.lease(of: id) else {
            throw ServiceError.invalidInput("No agent drives \(name).")
        }
        if change != .end {
            try await refuseIfSuspended(id)
        }
        switch change {
        case .pause:
            await pauseControl(of: id)
        case .resume:
            guard let resumed = leases.resume(id, at: .now) else { return lease }
            append(.controlResumed(holder: resumed.holder.displayName), for: id, name: self.name(of: id))
            // A kept clone's stop may take its diff first, and the agent drives meanwhile.
            let kept = keptForThePerson.remove(id) != nil
            await showControl(on: id)
            if kept {
                try? await discardClone(id, workspace: .take)
            }
        case .end:
            await endSession(on: id, because: .endedByPerson)
        }
        return leases.lease(of: id)
    }

    // Ends the session and reverts the machine's disks to its latest session snapshot, turning it off and starting it
    // again if it runs (ADR-0077 point 10), only while that is still the snapshot the person confirmed. A lease start
    // under way, with its snapshot, ends before the check, and none starts after it until the undo ends. The machine is
    // saved first, as its policy says, and a save that fails leaves the session going (ADR-0079).
    public func undoAgentSession(of name: String, expecting expected: SnapshotRecord.ID) async throws
        -> RevertResult
    {
        let machine = try await library.machine(named: name)
        await waitForLeaseStart(of: machine.id)
        guard !undoing.contains(machine.id) else { throw ServiceError.machineBeingReverted(machine.name) }
        undoing.insert(machine.id)
        defer { undoing.remove(machine.id) }
        guard let snapshot = try await library.snapshots(of: machine).last(where: { $0.session != nil }),
            let session = snapshot.session
        else {
            throw ServiceError.invalidInput("\(machine.name) has no snapshot of an agent's session to go back to.")
        }
        guard snapshot.id == expected else {
            throw ServiceError.sessionSnapshotChanged(machine: machine.name, latest: snapshot.name)
        }
        return try await revert(machine, to: snapshot, undoing: session)
    }

    // A start that ended is not waited for again while its caller has yet to clear it.
    private func waitForLeaseStart(of id: VirtualMachineID) async {
        var waited: Task<MachineLease, any Error>?
        while let start = leaseStarts[id], start != waited {
            _ = try? await start.value
            waited = start
        }
    }

    // A run's throwaway clone goes when its run ends, unless the person has taken it from the agent: then it stays
    // until they give control back, or its worker says nobody sees it any more (ADR-0085). A kept clone's workspace
    // goes at once when the run took its diff or was cancelled, and otherwise waits for the stop's diff (ADR-0082).
    // It returns once the clone is gone or kept, so the next run finds its place free (ADR-0033 point 7).
    public func discardRunClone(_ id: VirtualMachineID, workspace: WorkspaceAtStop) async throws {
        reapExitedWorkers()
        expireLeases()
        // Its worker handed the mark back to this osmatesd (ADR-0124 point 9).
        if keptForThePerson.contains(id) { return }
        if personsHold(on: id) != nil {
            if workspace != .take, let clone = try? await library.machines().first(where: { $0.id == id }),
                clone.workspace != nil
            {
                try? await forgetWorkspace(of: clone)
            }
            // The person may have resumed or ended the agent's session meanwhile.
            if personsHold(on: id) != nil {
                keptForThePerson.insert(id)
                await showControl(on: id)
                return
            }
        }
        try await discardClone(id, workspace: workspace)
        try await waitUntilDiscarded(id)
    }

    // The forced stop's bounds and the worker's exit, from the end of a diff the stop takes (ADR-0060, ADR-0082).
    private func waitUntilDiscarded(_ id: VirtualMachineID) async throws {
        let bound =
            timing.stopTimeout + timing.powerOffTimeout + timing.forceQuitTimeout + timing.turnOffWait
            + timing.workerExit
        var deadline = SuspendingClock.now + bound
        while !Task.isCancelled {
            if takingDiffs[id] != nil {
                deadline = SuspendingClock.now + bound
            } else if await isDiscarded(id) {
                return
            }
            guard SuspendingClock.now < deadline else {
                let problem: HostText =
                    isActive(id) ? "it did not stop within \(host: bound.spoken)." : "it stopped but was not deleted."
                throw ServiceFailure(explanation: Explanation(problem: problem))
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    // Deleted, or kept with the workspace whose diff was not taken (ADR-0082).
    private func isDiscarded(_ id: VirtualMachineID) async -> Bool {
        guard !isActive(id) else { return false }
        guard let clone = await library.machine(id: id) else { return true }
        return clone.workspace?.outstanding != nil
    }

    func personsHold(on id: VirtualMachineID) -> MachineLease? {
        guard let lease = leases.lease(of: id), lease.isPaused, records[id]?.status.state.isFinal == false else {
            return nil
        }
        return lease
    }

    // A running clone is deleted once it stops, a stopped one at once, but for one that keeps a workspace whose diff
    // the stop was to take. Nothing of the guest is kept, so its worker turns it off at once; a stop that takes the
    // workspace's diff first, or a worker that has not checked in, stops as any ephemeral machine's.
    func discardClone(_ id: VirtualMachineID, workspace: WorkspaceAtStop) async throws {
        reapExitedWorkers()
        let hasWorkspace = await library.machine(id: id)?.workspace != nil
        let takesDiff = workspace == .take && hasWorkspace
        if let record = records[id], !record.status.state.isFinal {
            _ = try await stop(id, force: record.control != nil && !takesDiff, workspace: workspace)
        } else if let clone = try await library.machines().first(where: { $0.id == id }) {
            if workspace == .take, clone.workspace != nil { return }
            try await deleteMachine(named: clone.name)
        }
    }

    public func acquireControl(of machine: String, minutes: Int?, waiting wait: Duration) async throws -> MachineLease {
        throw ServiceError.invalidInput("Only an agent's session takes a machine's lease.")
    }

    public func releaseControl(of machine: String) async throws {
        throw ServiceError.invalidInput("Only an agent's session gives a machine's lease back.")
    }
}
