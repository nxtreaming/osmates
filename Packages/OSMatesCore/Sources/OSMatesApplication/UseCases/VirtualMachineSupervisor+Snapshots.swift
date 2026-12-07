import Foundation
import OSMatesDomain

// Snapshots (ADR-0013, ADR-0079).
extension VirtualMachineSupervisor {
    // The person's, from the app or the command line.
    public func createSnapshot(of name: String, named snapshotName: String?, includingMemory: Bool, force: Bool)
        async throws -> SnapshotRecord
    {
        try await createSnapshot(
            of: name, named: snapshotName, includingMemory: includingMemory, origin: .manual, force: force)
    }

    // An agent's, which retention keeps by the policy's Keep, and which needs the room a program's in the guest does.
    public func createSnapshot(
        of name: String, named snapshotName: String?, includingMemory: Bool, force: Bool = false, by client: String
    ) async throws -> SnapshotRecord {
        try await createSnapshot(
            of: name, named: snapshotName, includingMemory: includingMemory, origin: .agent(client: client),
            force: force)
    }

    // The person's, by `osmates code`, which retention keeps by the policy's Keep (ADR-0163).
    public func snapshotCodeSession(of name: String, agent: CodingAgent) async throws -> SnapshotRecord {
        let machine = try await library.machine(named: name)
        // Memory is saved only of a running machine, or cloned from a suspended one's.
        var memory = machine.snapshotPolicy.includesMemory
        if memory, !isActive(machine.id) {
            memory = await isSuspended(machine)
        }
        return try await takeSnapshot(
            of: machine, origin: .codeSession(agent: agent, at: .now), includingMemory: memory)
    }

    private func createSnapshot(
        of name: String, named snapshotName: String?, includingMemory: Bool, origin: SnapshotOrigin, force: Bool
    ) async throws -> SnapshotRecord {
        let machine = try await library.machine(named: name)
        if let snapshotName {
            try await library.checkFreeName(snapshotName, of: machine)
        }
        try await refuseWhileItMayStall(machine, .snapshot(name: snapshotName, memory: includingMemory), force: force)
        return try await takeSnapshot(
            of: machine, origin: origin, named: snapshotName, includingMemory: includingMemory)
    }

    public func takeSnapshot(
        of machine: MachineConfiguration, origin: SnapshotOrigin, named snapshotName: String? = nil,
        includingMemory: Bool
    ) async throws -> SnapshotRecord {
        try await takeSnapshot(
            of: machine, origin: origin, named: snapshotName, includingMemory: includingMemory, excepting: nil)
    }

    // `firmware`, when given, is the record of the firmware.fd the snapshot holds, which the caller checked against
    // the file's digest; else config.json's stands for it.
    func takeSnapshot(
        of machine: MachineConfiguration, origin: SnapshotOrigin, named snapshotName: String? = nil,
        includingMemory: Bool, excepting job: JobID?, firmware: FirmwareRecord?? = nil
    ) async throws -> SnapshotRecord {
        try refuseWhileBusy(machine.id, name: machine.name, except: job)
        try Self.refuseTemplate(machine)
        if !isActive(machine.id) {
            try await refuseHeldElsewhere(machine)
        }
        // A suspended machine's memory is cloned, which takes no room until either copy changes (ADR-0064).
        let isSuspended = await isSuspended(machine)
        let savesMemory = includingMemory && !isSuspended
        try await library.checkRoom(savesMemory ? .memory : .snapshot, for: machine)
        if origin.kind == .agent,
            let refusal = try await library.snapshotRoom(for: machine, memory: savesMemory).refusal(
                of: machine.name, by: .agent)
        {
            throw ServiceError.snapshotFailed(refusal)
        }
        try refuseWhileBusy(machine.id, name: machine.name, except: job)
        return try await snapshot(
            of: machine, origin: origin, named: snapshotName, includingMemory: includingMemory, firmware: firmware)
    }

    // Every snapshot records the hardware it was taken with and keeps the screen as best it can: a running machine's
    // display right before, else the machine's newest screen, which the store clones. A running machine's hardware is
    // its run's, which a change recorded meanwhile does not alter. Retention that follows an automatic snapshot leaves
    // it in place if it fails (ADR-0079).
    private func snapshot(
        of machine: MachineConfiguration, origin: SnapshotOrigin, named snapshotName: String?, includingMemory: Bool,
        firmware: FirmwareRecord?? = nil
    ) async throws -> SnapshotRecord {
        let current = try await library.machines().first { $0.id == machine.id } ?? machine
        var hardware = current.hardware
        if isActive(machine.id), let spec = records[machine.id]?.spec {
            hardware.cpuCount = spec.cpuCount
            hardware.memorySize = spec.memorySize
            hardware.display = spec.display
            hardware.nestedVirtualization = spec.nestedVirtualization
            if case .firmware(let boot) = spec.boot {
                hardware.processor = boot.processor
            }
        }
        var snapshot = try await library.newSnapshot(
            named: snapshotName, origin: origin, hardware: hardware, includingMemory: includingMemory,
            partitionGrowth: current.partitionGrowth, windowsDrivers: current.windowsDrivers)
        // The build in the firmware.fd the snapshot holds (ADR-0172).
        snapshot.firmware = firmware ?? current.firmware
        var screen: Data?
        if isActive(machine.id) {
            // The worker takes a person's pause into the snapshot and refuses the host's hold (ADR-0048).
            let control = try runningMachine(machine.id, allowingPaused: true)
            if records[machine.id]?.spec.display != nil {
                screen = try? await control.screenshot(maxPixelSize: nil).png
            }
            holdForSnapshot(machine.id, true)
            defer { holdForSnapshot(machine.id, false) }
            // Memory of a run without the network device is restored without it (ADR-0078), and with the tools share,
            // Rosetta and sound the run had (ADR-0093, ADR-0134, ADR-0144).
            snapshot.withoutNetwork =
                includingMemory && records[machine.id]?.spec.network == nil && machine.network != nil
            snapshot.guestTools = includingMemory ? records[machine.id]?.spec.guestTools : nil
            snapshot.rosetta = includingMemory ? records[machine.id]?.spec.rosetta : nil
            snapshot.frameworkSound = includingMemory ? records[machine.id]?.spec.frameworkSound : nil
            snapshot.discController = includingMemory ? records[machine.id]?.spec.discController : nil
            do {
                let taken = try await control.snapshot(
                    into: library.stagedSnapshot(snapshot, of: machine), includingMemory: includingMemory)
                // The memory's path, which its revert resumes on, as the worker had it at the save (ADR-0086
                // decision 3).
                if includingMemory {
                    guard let path = taken.networkPath else {
                        throw ServiceError.snapshotFailed("the worker did not say which network path the memory has")
                    }
                    snapshot.networkPath = path
                    // The disc the saved drive holds, as the worker had it at the save, which a revert puts back
                    // (ADR-0152).
                    snapshot.disc = taken.disc
                }
                snapshot.isCrashConsistent = !taken.isWhole
            } catch {
                await library.discardStagedSnapshot(snapshot, of: machine)
                throw (error as? ServiceError) ?? ServiceError.snapshotFailed(String(describing: error))
            }
        } else {
            // A suspended machine's snapshot without memory has the disks the suspend left, flushed or not (ADR-0064).
            let held = await library.suspension(of: machine)
            if includingMemory, case .unreadable(let reason) = held {
                throw ServiceError.suspensionUnreadable(machine.name, reason: reason)
            }
            guard !includingMemory || held != nil else {
                throw ServiceError.invalidSpecification(
                    "Memory can be saved only while the machine runs, or from its suspension.")
            }
            if let held {
                if includingMemory, let suspension = held.suspension {
                    snapshot.hostBuild = suspension.hostBuild
                    snapshot.withoutNetwork = suspension.withoutNetwork && machine.network != nil
                    snapshot.guestTools = suspension.guestTools
                    snapshot.rosetta = suspension.rosetta
                    snapshot.frameworkSound = suspension.frameworkSound
                    snapshot.networkPath = suspension.networkPath
                    snapshot.disc = machine.disc
                    snapshot.discController = suspension.discController
                } else {
                    // A record that cannot be read does not say whether the agent flushed the disks.
                    snapshot.isCrashConsistent = held.suspension?.flushed != true
                }
            }
            try await library.stageSnapshot(snapshot, of: machine, withSuspendedMemory: includingMemory)
        }
        try await library.commitSnapshot(snapshot, screen: screen, of: machine)
        append(.snapshotsChanged, for: machine.id, name: machine.name)
        // A manual snapshot is the request's, which the trail records, and so is one a program in the guest, an agent
        // or `osmates code` asked for.
        if snapshot.origin.isAutomatic {
            if ![.guest, .agent, .codeSession].contains(snapshot.origin.kind) {
                audit?.note(.snapshot(machine: AuditMachine(id: machine.id, name: machine.name), snapshot: snapshot))
            }
            await prune(machine, kinds: [snapshot.origin.kind])
        }
        return snapshot
    }

    func prune(_ machine: MachineConfiguration, kinds: [SnapshotOrigin.Kind]) async {
        let (pruned, failure) = await library.prune(machine, kinds: kinds)
        if !pruned.isEmpty {
            append(.snapshotsChanged, for: machine.id, name: machine.name)
            audit?.note(.snapshotsPruned(machine: AuditMachine(id: machine.id, name: machine.name), snapshots: pruned))
        }
        if let failure {
            append(.retentionFailed(reason: failure), for: machine.id, name: machine.name)
        }
    }

    public func snapshots(of name: String, includingReclaimableBytes: Bool) async throws -> [SnapshotDetails] {
        try await library.snapshotDetails(
            of: library.machine(named: name), includingReclaimableBytes: includingReclaimableBytes)
    }

    // Without what deleting each frees, which takes a file system call per file.
    public func snapshotRecords(of name: String) async throws -> [SnapshotRecord] {
        try await library.snapshots(of: library.machine(named: name))
    }

    public func revert(_ name: String, to snapshotName: String) async throws -> RevertResult {
        let machine = try await library.machine(named: name)
        try refuseWhileBusy(machine.id, name: machine.name)
        return try await revert(machine, to: try await library.snapshot(named: snapshotName, of: machine))
    }

    // An ephemeral machine that stopped meanwhile was left for the revert to start again; one it leaves stopped, failed
    // or shut down, goes now (ADR-0033). One that was stopped before the revert stays.
    func revert(
        _ machine: MachineConfiguration, to target: SnapshotRecord, undoing session: AgentSessionMark? = nil,
        answering: GuestAnswering? = nil
    ) async throws -> RevertResult {
        cancelGuestRestart(machine.id)
        try refuseWhileBusy(machine.id, name: machine.name)
        try Self.refuseTemplate(machine)
        try refuseDuringWorkspaceWork(machine)
        try await refuseHeldElsewhere(machine)
        // A revert that boots is a launch, refused before it changes anything (ADR-0093 point 5, ADR-0132).
        if target.includesMemory || isActive(machine.id) {
            try await library.checkHardware(of: machine)
            try await gate.allowLaunch()
        }
        let wasActive = isActive(machine.id)
        // A running machine keeps its place through the revert; a stopped one that boots takes one (ADR-0104, ADR-0164).
        if wasActive {
            keptPlaces.insert(machine.id)
        } else if target.includesMemory,
            let refusal = await takePlace(
                for: machine.id, name: machine.name, isMacOS: machine.operatingSystem == .macOS, canWait: false)
        {
            throw refusal
        }
        defer { releasePlace(of: machine.id) }
        let result: Result<RevertResult, any Error>
        do {
            result = .success(try await revertAndRestart(machine, to: target, undoing: session, answering: answering))
        } catch {
            result = .failure(error)
        }
        if wasActive, !isActive(machine.id) {
            await removeIfEphemeral(machine.id)
        }
        return try result.get()
    }

    // Saves the machine first, as its policy says, then puts the snapshot back (ADR-0079). The machine counts as being
    // reverted from the start, and the snapshot it goes to stays until the end. Undo Agent Session ends `undoing`
    // once the machine is saved, so that a save that fails leaves the session as it was. A machine that was running
    // starts again with its run's window and network choice; memory takes the network it was saved with (ADR-0078).
    // A program's revert in the guest gets its answer once the machine is saved, before it goes; the guest hears of
    // every revert, whoever asked (ADR-0131).
    private func revertAndRestart(
        _ machine: MachineConfiguration, to target: SnapshotRecord, undoing session: AgentSessionMark?,
        answering: GuestAnswering?
    ) async throws -> RevertResult {
        reverting.insert(machine.id)
        // A machine that became a template since the revert's checks keeps its disk (ADR-0161).
        let isTemplate = await library.machine(id: machine.id)?.isTemplate == true
        if isTemplate || templating.contains(machine.id) {
            reverting.remove(machine.id)
            throw ServiceError.machineIsTemplate(machine.name)
        }
        await library.beginRevert(to: target)
        let saved: (before: SnapshotRecord?, notBecause: String?)
        let reverted: MachineConfiguration
        let run: StartOptions?
        let memoryLeftOut: (notice: String, note: String)?
        do {
            saved = try await saveBeforeRevert(
                machine, to: target, undoing: session?.clientName, forGuest: answering != nil)
            await answering?(saved.before != nil)
            if let session {
                await endSession(on: machine.id, because: .undone)
                if session.isLive {
                    await markSessionEnded(session.session, on: [machine.id])
                }
            }
            // Memory with Rosetta's share does not restore without it, nor memory that records the Mac's microphone
            // under an agent's lease or for a program once the microphone is off: the reverted disk starts instead, as
            // when memory does not load (ADR-0134, ADR-0144 point 8), and the revert's notice says so (ADR-0131 point
            // 11).
            memoryLeftOut = memoryNotRestored(of: target, on: machine, forGuest: answering != nil)
            if target.includesMemory, memoryLeftOut == nil, target.frameworkSound?.records == true {
                recordingRestores.insert(machine.id)
            }
            (reverted, run) = try await revertFiles(of: machine, to: target, bootedBecause: memoryLeftOut?.notice)
        } catch {
            reverting.remove(machine.id)
            recordingRestores.remove(machine.id)
            await library.endRevert(to: target)
            throw error
        }
        defer { recordingRestores.remove(machine.id) }
        reverting.remove(machine.id)
        await library.endRevert(to: target)
        append(.snapshotsChanged, for: machine.id, name: machine.name)
        // The guest goes back to before its workspace was copied in (ADR-0082).
        if let workspace = reverted.workspace, workspace.snapshotsBefore.contains(target.id) {
            try? await forgetWorkspace(of: reverted)
            append(
                .workspaceForgotten(reason: "reverted to snapshot \(target.name), taken before the push"),
                for: machine.id, name: machine.name)
        }
        if target.includesMemory || run != nil {
            // After the files, so that the room the old ones give back counts; a refusal leaves the machine reverted
            // and stopped (ADR-0073).
            try await library.checkRoom(.start, for: reverted)
            try refuseWhileBusy(machine.id, name: machine.name)
        }
        var spec = library.spec(for: reverted)
        let status: VirtualMachineStatus
        let lock = library.machineLock(of: machine.id)
        if let memoryLeftOut {
            status = try await coldStart(
                reverted, options: run ?? StartOptions(),
                startNote: "Started from \(target.name)'s disk: \(memoryLeftOut.note).")
        } else if target.includesMemory {
            spec.savedState = .snapshot(library.savedState(of: target, of: machine))
            if target.withoutNetwork {
                spec.network = nil
            }
            // Its memory was saved with the first-run tools the run had (ADR-0093 point 13, ADR-0117).
            if spec.guestTools != nil {
                spec.setGuestTools(target.guestTools ?? true)
                await resetAnswerInRun(of: reverted)
            }
            spec.rosetta = target.rosetta
            spec.discController = target.discController
            spec.savedNetworkPath = target.networkPath
            status = try await launch(
                spec, installation: nil, lock: lock, opensWindow: run?.opensWindow ?? true,
                savedSound: target.frameworkSound)
        } else if let run {
            status = try await coldStart(reverted, options: run)
        } else {
            status = VirtualMachineStatus(
                id: machine.id, name: machine.name, state: .stopped, display: reverted.display)
        }
        return RevertResult(status: status, savedBefore: saved.before, notSavedBecause: saved.notBecause)
    }

    // The revert's notice to the guest, and the start's note. Memory that records the Mac's microphone does not come
    // back under an agent's lease, nor through a program in the guest once the person turned the microphone off.
    private func memoryNotRestored(of target: SnapshotRecord, on machine: MachineConfiguration, forGuest: Bool) -> (
        notice: String, note: String
    )? {
        guard target.includesMemory else { return nil }
        let recording = target.frameworkSound?.records == true
        let reason: String
        if machine.engine == .virtualization, target.discController == nil {
            reason = Self.noDiscController
        } else if target.rosetta == true, rosettaAvailability() != .installed {
            reason = "has Rosetta, which this Mac doesn't have now"
        } else if recording, currentLease(of: machine.id) != nil {
            reason = "records the Mac's microphone, which no run does while an agent's session holds the machine"
        } else if recording, forGuest, machine.sound?.microphone != true {
            reason = "records the Mac's microphone, which is off now, and a program's revert does not turn it back on"
        } else {
            return nil
        }
        return ("it " + reason, "its memory " + reason)
    }

    // A machine that is starting is waited for, one that shuts down is stopped first, and one the host holds is
    // reverted unsaved, with an event (ADR-0046). Memory the machine refuses leaves its disks to be saved, with an event
    // too, as a scheduled snapshot does (ADR-0079 point 13).
    private func saveBeforeRevert(
        _ machine: MachineConfiguration, to target: SnapshotRecord, undoing: String?, forGuest: Bool = false
    ) async throws -> (before: SnapshotRecord?, notBecause: String?) {
        if records[machine.id]?.status.state == .starting {
            _ = try? await startedMachine(machine.id, allowingPaused: true)
        }
        let status = isActive(machine.id) ? records[machine.id]?.status : nil
        let isSuspended = await isSuspended(machine)
        let state = status?.state ?? (isSuspended ? .suspended : .stopped)
        let saved = machine.savedBeforeRevert(state: state, pauseReason: status?.pauseReason)
        switch saved {
        case .notAsked:
            return (
                nil,
                machine.isEphemeral
                    ? "\(machine.name) is temporary, so nothing is saved before a revert."
                    : "\(machine.name)'s snapshot policy saves nothing before a revert."
            )
        case .nothing(let reason):
            let refusal = "OSMates can't save \(machine.name) first, because \(reason.cause)."
            append(.automaticSnapshotFailed(reason: refusal), for: machine.id, name: machine.name)
            return (nil, refusal)
        case .disk, .wholeMachine:
            do {
                if status?.state == .stopping {
                    guard try await stopDiscarding(machine.id) else {
                        throw ServiceError.controlFailed("\(machine.name) did not stop.")
                    }
                }
                let savesMemory = saved == .wholeMachine && state != .suspended
                try await library.checkRoom(savesMemory ? .memory : .snapshot, for: machine)
                // A program's revert saves under its own kind, with the room a snapshot it asks for needs (ADR-0131).
                if forGuest,
                    let refusal = try await library.snapshotRoom(for: machine, memory: savesMemory).refusal(
                        of: machine.name, by: .programs)
                {
                    throw ServiceError.snapshotFailed(refusal)
                }
                let origin =
                    forGuest
                    ? SnapshotOrigin.beforeGuestRevert(target: target.name)
                    : SnapshotOrigin.beforeRevert(target: target.name, undoing: undoing)
                do {
                    let before = try await snapshot(
                        of: machine, origin: origin, named: nil, includingMemory: saved == .wholeMachine)
                    return (before, nil)
                } catch ServiceError.memoryNotSaved(_, let reason) {
                    let before = try await snapshot(of: machine, origin: origin, named: nil, includingMemory: false)
                    append(.automaticSnapshotWithoutMemory(reason: reason), for: machine.id, name: machine.name)
                    return (before, "\(machine.name)'s memory was not saved first, because \(reason).")
                }
            } catch {
                throw ServiceError.snapshotFailed(
                    "\(machine.name) was not reverted, because its current state could not be saved first: "
                        + ((error as? ServiceError)?.description ?? String(describing: error)))
            }
        }
    }

    // A compaction that read the old disk would swap it back over the reverted one. The running state is discarded, so
    // the machine is turned off without its guest's shutdown; one that was shutting down is waited for and stays
    // stopped (ADR-0064 point 20). `run` is the choice of the run it turned off, nil when it leaves the machine stopped.
    private func revertFiles(of machine: MachineConfiguration, to snapshot: SnapshotRecord, bootedBecause: String?)
        async throws -> (machine: MachineConfiguration, run: StartOptions?)
    {
        let wasRunning = isActive(machine.id) && records[machine.id]?.status.state != .stopping
        let run = wasRunning ? records[machine.id].map { choice(of: $0, for: machine) } : nil
        if wasRunning {
            try await turnOffForRevert(machine)
        } else if isActive(machine.id) {
            guard try await stopDiscarding(machine.id) else {
                throw ServiceError.controlFailed("\(machine.name) did not stop.")
            }
        }
        let wasSuspended = await isSuspended(machine)
        let reverted = try await library.revert(
            machine, to: snapshot, by: RevertContext.by ?? .person, bootedBecause: bootedBecause)
        if wasSuspended {
            noteSuspensionDiscarded(machine.id, name: machine.name)
        }
        forgetLayout(of: machine.id)
        countLayout(of: machine)
        return (reverted, run)
    }

    func choice(of record: Record, for machine: MachineConfiguration) -> StartOptions {
        StartOptions(
            opensWindow: record.opensWindow, withoutNetwork: record.spec.network == nil && machine.network != nil)
    }

    // A worker that has not checked in cannot be asked, so it is force-quit, which it answers as a forced stop
    // (ADR-0060), not quit as the Dock does, which may ask or suspend (ADR-0091).
    private func turnOffForRevert(_ machine: MachineConfiguration) async throws {
        reapExitedWorkers()
        if let record = records[machine.id], !record.status.state.isFinal, record.control == nil,
            let worker = record.status.workerProcessIdentifier ?? record.launched
        {
            records[machine.id]?.poweringOff = true
            update(machine.id) { $0.state = .stopping }
            await forceQuit(
                worker, of: machine.id, name: machine.name,
                because: "osmatesd force-quit the worker, which had not checked in.")
        } else {
            try await forceStop(machine.id, keepingThumbnail: false)
        }
        guard try await waitUntilFinal(machine.id, timeout: timing.turnOffWait) else {
            throw ServiceError.controlFailed("\(machine.name) did not turn off.")
        }
    }

    public func deleteSnapshot(_ snapshotName: String, of name: String, force: Bool) async throws {
        let machine = try await library.machine(named: name)
        let snapshot = try await library.snapshot(named: snapshotName, of: machine)
        try await refuseWhileItMayStall(machine, .deleteSnapshot(snapshotName), force: force)
        try await library.deleteSnapshot(snapshot, of: machine)
        append(.snapshotsChanged, for: machine.id, name: machine.name)
    }

    // Read and written in the machine's turn, so that an edit and a session's end both land.
    public func editSnapshot(_ snapshotName: String, of name: String, _ edit: SnapshotEdit) async throws
        -> SnapshotRecord
    {
        let machine = try await library.machine(named: name)
        let turn = Turn(machine: machine.id, kind: .manifests)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        var snapshot = try await library.snapshot(named: snapshotName, of: machine)
        if let newName = edit.name {
            try await library.checkFreeName(newName, of: machine, besides: snapshot.id)
            snapshot.name = newName
        }
        if let isKept = edit.isKept {
            snapshot.isKept = isKept
        }
        try await library.updateSnapshot(snapshot, of: machine)
        append(.snapshotsChanged, for: machine.id, name: machine.name)
        return snapshot
    }

    public func snapshotScreen(_ snapshotName: String, of name: String) async throws -> Data? {
        let machine = try await library.machine(named: name)
        return try await library.snapshotScreen(library.snapshot(named: snapshotName, of: machine), of: machine)
    }

    public func resourceLimits(of name: String) async throws -> ResourceLimits {
        library.resourceLimits(of: try await library.machine(named: name))
    }

    // An event of a library machine, which may have no record here.
    func announce(_ kind: VirtualMachineEvent.Kind, for machine: MachineConfiguration) {
        append(kind, for: machine.id, name: machine.name)
    }

    // An event of a machine that may have ended, or left the library, since; by the name it had (ADR-0168).
    public func announce(_ kind: VirtualMachineEvent.Kind, for id: VirtualMachineID, name: String) {
        append(kind, for: id, name: name)
    }

    // The machine's state, nil for one that does not run.
    func state(of id: VirtualMachineID) -> VirtualMachineStatus? {
        reapExitedWorkers()
        return records[id].flatMap { $0.status.state.isFinal ? nil : $0.status }
    }
}
