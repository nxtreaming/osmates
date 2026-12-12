import Foundation
import OSMatesDomain

// Snapshots, pauses and resumes, which take the lifecycle turn one at a time.
extension VirtualMachineRunner {
    // A guest the person paused writes nothing, so its snapshot without memory is crash-consistent (ADR-0048). The
    // hold can last seconds, which a running machine says, and the guest's clock is set after it (ADR-0053).
    public func snapshot(into directory: URL, includingMemory: Bool) async throws -> SnapshotTaken {
        try await withLifecycleTurn {
            // Asked first, so that a stop or a hold that comes while the guest answers meets the checks below.
            let refusal = includingMemory ? await savedMemoryRefusal() : nil
            // The guest's grace has started, and a hold would take from it.
            guard !isShuttingDown else { throw ServiceError.workerNotReady(machineName) }
            if let pauseReason, pauseReason != .person {
                throw ServiceError.machinePaused(machineName, pauseReason.description, reason: pauseReason)
            }
            if includingMemory {
                // An engine that cannot save this run's memory, such as a run on the basic display (ADR-0114).
                if case .unsupported(let reason) = memorySaving {
                    throw ServiceError.memoryNotSaved(machineName, reason: reason)
                }
                try checkRoomForMemory(in: directory)
                if let refusal {
                    throw ServiceError.memoryNotSaved(machineName, reason: "\(refusal)")
                }
                if let refusal = await stopGPUForSave() {
                    throw ServiceError.memoryNotSaved(machineName, reason: "\(refusal)")
                }
            }
            let wasRunning = pauseReason == nil
            isTakingSnapshot = true
            // A request in flight would time out in the hold and read as the guest's own failure.
            let heldCheck = wasRunning && holdReadinessCheck()
            if wasRunning {
                quiet.hold(Self.takingSnapshot, at: guestNow)
                showSnapshotLater()
            }
            // With memory too: its disks then boot on their own should the memory not load (ADR-0079).
            let flushed = wasRunning ? await flushGuestDisks(within: timing.snapshotFlush) : false
            let isWhole = includingMemory || flushed
            let networkPath = includingMemory ? savedNetworkPath : nil
            let disc = includingMemory ? assignment?.spec.discDrives?.first?.disc : nil
            if wasRunning {
                await forEachResizing { await $0.guestPaused() }
            }
            let outcome = await Result {
                try await withRunningMachine {
                    try await $0.snapshot(into: directory, includingMemory: includingMemory)
                }
            }
            isTakingSnapshot = false
            quiet.hold(pauseReason?.description, at: guestNow)
            agentChanged()
            await endSnapshotNotice()
            if wasRunning {
                // A clock step that began before the hold and ends after it leaves the clock to be set again.
                clockFellBehind()
                startClockStep()
                if pauseReason == nil, !isShuttingDown {
                    await forEachResizing { await $0.guestResumed() }
                    await takeUpHeldDisplay()
                    if heldCheck {
                        resumeReadinessCheck()
                    }
                }
            }
            await startGPUAfterSave()
            try outcome.get()
            return SnapshotTaken(isWhole: isWhole, networkPath: networkPath, disc: disc)
        }
    }

    static let takingSnapshot = "Taking a snapshot."

    // The space for important use, as Apple asks for data a person asked to store.
    func checkRoomForMemory(in directory: URL) throws {
        guard let memorySize = assignment?.spec.memorySize, let capacity else { return }
        let volume: LibraryVolume
        do {
            volume = try capacity(directory)
        } catch {
            log("The room for the snapshot's memory cannot be read, so the save goes ahead: \(error)")
            return
        }
        let needed = SavedStateFiles.spaceNeeded(forMemory: memorySize)
        guard volume.available >= needed else {
            throw ServiceError.insufficientSpace(
                needed: needed, available: volume.available, volume: volume.name, purpose: .memory)
        }
    }

    private func showSnapshotLater() {
        let shown = guestNow + timing.snapshotShownAfter
        snapshotNotice = Task { [weak self] in
            try? await self?.sleep(until: shown)
            guard !Task.isCancelled else { return }
            await self?.showSnapshot()
        }
    }

    private func showSnapshot() async {
        guard isTakingSnapshot, state == .running, pauseReason == nil, !isShuttingDown else { return }
        isSnapshotShown = true
        publish { $0.isTakingSnapshot = true }
        await report(.running, detail: Self.takingSnapshot)
    }

    private func endSnapshotNotice() async {
        snapshotNotice?.cancel()
        snapshotNotice = nil
        guard isSnapshotShown else { return }
        isSnapshotShown = false
        publish { $0.isTakingSnapshot = false }
        if state == .running, pauseReason == nil {
            await report(.running, detail: shutDownRequest == nil ? nil : Self.shutDownRequested)
        }
    }

    // The machine reports the pause before this returns, so that no input lands after it. With no input running, what
    // callers hold goes up first, while the guest takes it: Virtualization.framework lets go of the keyboard at a pause
    // but not of the pointer (ADR-0054).
    public func pause() async throws {
        try await withLifecycleTurn {
            guard let machine, await machine.isRunning, !isShuttingDown else {
                throw ServiceError.workerNotReady(machineName)
            }
            guard pauseReason != .person else { return }
            isPausing = true
            defer { isPausing = false }
            if inputTurns.takeIfFree() {
                await letGoOfCallersInput()
                inputTurns.pass()
            }
            try await withRunningMachine { try await $0.pause() }
            if pauseReason == nil {
                await enterPause(.person)
            }
        }
    }

    // Ends the person's pause and a hold for the Mac's sleep, whichever stand (ADR-0109).
    public func resume() async throws {
        try await withLifecycleTurn {
            guard !isShuttingDown else { throw ServiceError.workerNotReady(machineName) }
            try await liftPersonsPause(endingSleepHold: true)
        }
    }

    // Inside a lifecycle turn: the host's other holds stay. The sleep's hold goes first, so that the person's resume
    // reports the machine running at once.
    func liftPersonsPause(endingSleepHold: Bool) async throws {
        guard let machine, await machine.isRunning else { throw ServiceError.workerNotReady(machineName) }
        guard let reason = pauseReason else { throw ServiceError.notPaused(machineName) }
        let lifts: Set<PauseReason> = endingSleepHold ? [.person, .hostAsleep] : [.person]
        guard lifts.contains(reason) else { throw ServiceError.notPausedByPerson(machineName, reason.description) }
        if endingSleepHold {
            await releaseSleepHold(of: machine)
        }
        if reason == .person {
            try await withRunningMachine { try await $0.resume() }
        }
        if let reason = pauseReason, lifts.contains(reason) {
            await leavePause()
        }
    }

    // Snapshots, pauses and resumes one at a time: a resume during a snapshot that saves a paused machine would find
    // nothing to resume.
    func withLifecycleTurn<Result: Sendable>(_ body: () async throws -> Result) async rethrows -> Result {
        try await lifecycleTurns.run(body)
    }

    // At once: a guest whose agent is not connected, or is being updated, gets crash-consistent disks, as one whose
    // flush outlasts `limit`.
    func flushGuestDisks(within limit: Duration) async -> Bool {
        guard case .ready(let agent, _) = agent, agent.isConnected else { return false }
        return (try? await withTimeout(limit) { try await agent.flushDisks() }) != nil
    }
}
