import Foundation
import OSMatesDomain

// How a worker's quit ends its machine: the person's Suspend or Shut Down, or macOS's suspend that falls back to a
// shutdown (ADR-0091).
public enum QuitWay: Hashable, Sendable {
    case suspend
    case shutDown
    case suspendElseShutDown
}

// A suspend saves the machine's memory and devices to its bundle's `suspended/` and turns it off; `vm start` resumes
// from there, and the folder goes once the memory is read (ADR-0064).
extension VirtualMachineRunner {
    static let savingToSuspend = "Saving the machine's memory to suspend it."

    // Nil when the machine can suspend now. A machine the person paused can; one the host holds cannot, nor one whose
    // memory would not load (ADR-0079 point 13).
    public func suspendRefusal() async -> SuspendRefusal? {
        guard let spec = assignment?.spec, spec.suspension != nil, suspensions != nil else { return .noPlace }
        // Asked first, so that a stop or a hold that comes while the guest answers meets the checks below.
        let unsaved = await savedMemoryRefusal()
        guard let machine, await machine.isRunning, state == .running || state == .paused else {
            return state == .starting ? .starting : .notRunning
        }
        if case .unsupported(let reason) = memorySaving {
            return .unsupported(reason)
        }
        if let pauseReason, pauseReason != .person {
            return .held(pauseReason)
        }
        if isShuttingDown {
            return .shuttingDown
        }
        return unsaved.map(SuspendRefusal.memoryRefused)
    }

    func learnMemorySaving(of machine: any RunningMachine) async {
        memorySaving = await machine.memorySaving
        await publishCanSuspend()
    }

    // A machine whose memory needs the guest's USB driver can suspend once its agent named every controller driven.
    private var savesMemory: Bool {
        let saves =
            switch memorySaving {
            case .supported: true
            case .whileGuestDrivesUSB: usbControllers.map { SavedMemoryRefusal(controllers: $0) == nil } ?? false
            case .whileGuestStopsGPU: true
            case .unsupported: false
            }
        return assignment?.spec.suspension != nil && suspensions != nil && saves && usb.attached.isEmpty
    }

    // The window offers Suspend from the report, and osmatesd lists it from the event (ADR-0111).
    func publishCanSuspend() async {
        let canSuspend = savesMemory
        publish { $0.canSuspend = canSuspend }
        // A machine starts unable to suspend, which is no news.
        guard canSuspend != recordedCanSuspend else { return }
        await recordCanSuspend()
    }

    // Again after a rejoin, since a restarted osmatesd starts at false.
    func recordCanSuspend() async {
        let canSuspend = savesMemory
        recordedCanSuspend = canSuspend
        await record(.suspendable(canSuspend))
    }

    public func suspend() async throws -> Suspension {
        try await suspend(keepingWindow: false)
    }

    // osmatesd's suspend and a quit end the worker with the machine; the window's keeps the window (ADR-0048).
    public func suspend(keepingWindow: Bool) async throws -> Suspension {
        if !keepingWindow {
            suspendEndsWorker = true
        }
        do {
            if let suspending {
                return try await suspending.value
            }
            let task = Task { try await self.saveAndTurnOff() }
            suspending = task
            do {
                return try await task.value
            } catch {
                suspending = nil
                throw error
            }
        } catch {
            // A stop or a quit that came meanwhile still ends the worker.
            if !keepingWindow {
                suspendEndsWorker = false
            }
            throw error
        }
    }

    // Returns once the machine ended, so that osmatesd hears of it before the worker exits. A suspend the person chose
    // that fails throws and keeps the machine; macOS's quit shuts it down instead (ADR-0091). A hold for the Mac's sleep
    // goes first: only a full wake shows the Quit (ADR-0109).
    public func quit(_ way: QuitWay) async throws {
        await liftSleepHold()
        switch way {
        case .suspend:
            _ = try await suspend(keepingWindow: false)
            await waitForRunEnd()
        case .shutDown:
            endsWorker = true
            await shutDown()
        case .suspendElseShutDown:
            endsWorker = true
            if let refusal = await suspendRefusal(), suspending == nil {
                log("The quit shuts the machine down: it cannot be suspended, because \(refusal).")
                return await shutDown()
            }
            do {
                _ = try await suspend(keepingWindow: false)
                await waitForRunEnd()
            } catch {
                log("The quit shuts the machine down: \(error)")
                await shutDown()
            }
        }
    }

    // True once a suspend under way ended the machine; false when there was none or it failed.
    func suspendEnded() async -> Bool {
        guard let suspending, (try? await suspending.value) != nil else { return false }
        await waitForRunEnd()
        return true
    }

    // The flush is bounded, and a guest without a connected agent goes without it: its disks are then as after a power
    // cut should the memory be lost. The guest's clock stands still from the hold.
    private func saveAndTurnOff() async throws -> Suspension {
        try await withLifecycleTurn {
            let name = assignment?.spec.name ?? id.description
            if let refusal = await suspendRefusal() {
                throw ServiceError.cannotSuspend(name, reason: refusal.description)
            }
            guard let machine, let suspensions, let spec = assignment?.spec, let folder = spec.suspension else {
                throw ServiceError.cannotSuspend(name, reason: "it has no place to save its memory")
            }
            let place = SuspensionFiles(url: folder)
            try checkRoomForMemory(in: place.url)
            if let refusal = await stopGPUForSave() {
                throw ServiceError.cannotSuspend(name, reason: refusal.description)
            }
            let flushed = pauseReason == nil ? await flushGuestDisks(within: timing.suspendFlush) : false
            let withoutNetwork = spec.network == nil
            let guestTools = spec.guestTools
            let hasRosetta = spec.rosetta
            let sound = builtSound ?? spec.frameworkSound
            let discController = spec.discController
            let networkPath = savedNetworkPath
            isSuspending = true
            publish { $0.isSuspending = true }
            quiet.hold(Self.savingToSuspend, at: guestNow)
            let heldCheck = holdReadinessCheck()
            let wasPaused = pauseReason
            await report(.stopping, detail: Self.savingToSuspend)
            await forEachResizing { await $0.guestPaused() }
            do {
                try suspensions.stage(place)
                let hostBuild = hostBuild
                let saved = try await machine.suspend(into: place.staged.savedState) { saved in
                    try suspensions.commit(
                        Self.suspension(
                            saved, hostBuild: hostBuild, flushed: flushed, withoutNetwork: withoutNetwork,
                            guestTools: guestTools, rosetta: hasRosetta, sound: sound, networkPath: networkPath,
                            discController: discController),
                        to: place)
                }
                let suspension = Self.suspension(
                    saved, hostBuild: hostBuild, flushed: flushed, withoutNetwork: withoutNetwork,
                    guestTools: guestTools, rosetta: hasRosetta, sound: sound, networkPath: networkPath,
                    discController: discController)
                self.suspension = suspension
                log("Suspended the machine: \(suspension.summary).")
                return suspension
            } catch {
                suspensions.discardStaged(place)
                isSuspending = false
                publish { $0.isSuspending = false }
                quiet.hold(pauseReason?.description, at: guestNow)
                if isForcingStop {
                    // The run loop reports the forced stop that turned the machine off during the save.
                    log("The machine was turned off during its suspend: \(error)")
                } else if wasPaused == nil {
                    log("The machine runs on: its suspend failed: \(error)")
                    await forEachResizing { await $0.guestResumed() }
                    clockFellBehind()
                    startClockStep()
                    if heldCheck {
                        resumeReadinessCheck()
                    }
                    await report(.running)
                    await takeUpHeldDisplay()
                    await startGPUAfterSave()
                } else if let wasPaused {
                    log("The machine stays paused: its suspend failed: \(error)")
                    await report(.paused, detail: wasPaused.description)
                }
                if let error = error as? ServiceError { throw error }
                throw ServiceError.cannotSuspend(name, reason: "its save failed: \(error)")
            }
        }
    }

    private static func suspension(
        _ saved: SavedMachine, hostBuild: String?, flushed: Bool, withoutNetwork: Bool, guestTools: Bool?,
        rosetta: Bool?, sound: FrameworkSound?, networkPath: SavedNetworkPath, discController: Bool?
    ) -> Suspension {
        Suspension(
            savedAt: saved.savedAt, hostBuild: hostBuild, bytes: saved.bytes, flushed: flushed,
            withoutNetwork: withoutNetwork, guestTools: guestTools, rosetta: rosetta, frameworkSound: sound,
            networkPath: networkPath, discController: discController)
    }

    // The run loop can hear the engine's end before the suspend returns, so the record is read back then.
    func reportSuspended() async {
        isSuspending = false
        publish { $0.isSuspending = false }
        if suspension == nil, let folder = assignment?.spec.suspension {
            suspension = try? suspensions?.suspension(at: SuspensionFiles(url: folder))
        }
        await report(.suspended, detail: nil, suspension: suspension)
    }

    // A machine is not booted over its suspension, nor over one whose record cannot be read: its memory would no
    // longer meet its disks. It stays suspended, with the refusal; true when it was refused.
    func refuseColdStart(of spec: VirtualMachineSpec) async -> Bool {
        guard spec.savedState != .suspension, let folder = spec.suspension, let suspensions,
            let held = suspensions.held(at: SuspensionFiles(url: folder))
        else { return false }
        let refusal =
            switch held {
            case .saved: Self.suspendedRefusal(spec.name)
            case .unreadable(let reason): ServiceError.suspensionUnreadable(spec.name, reason: reason).description
            }
        log(refusal)
        await report(.suspended, detail: refusal, suspension: held.suspension)
        return true
    }

    // osmatesd resumes a library machine itself, so this is mostly a spec file's.
    static func suspendedRefusal(_ name: String) -> String {
        "\(name) is suspended, so it does not boot over its saved memory. A start resumes it, a spec file's with "
            + "savedState suspension in the spec; a stop that discards the memory turns it off."
    }

    // The suspension's folder goes once its memory is read, before the guest runs, so that a crash after is a power
    // cut and never a second resume of the same memory.
    func consumeSuspension(of spec: VirtualMachineSpec) -> @Sendable () throws -> Void {
        guard spec.savedState == .suspension, let folder = spec.suspension, let suspensions else { return {} }
        return { try suspensions.discard(SuspensionFiles(url: folder)) }
    }

    // A snapshot's memory that does not load lets osmatesd boot the reverted disk; a suspension's stays, for a later
    // start or a discard, unless the update saved it, which osmatesd decides from the failure the report carries
    // (ADR-0093 point 10). osmatesd words what the person can do, with the builds it knows (ADR-0104).
    func reportUnrestored(_ failure: MachineRestoreFailure, of spec: VirtualMachineSpec) async {
        guard spec.savedState == .suspension, let folder = spec.suspension else {
            log("\(failure) osmatesd starts the machine from its disk instead.")
            return await report(.stopped, detail: "\(failure)", restoreFailure: "\(failure)")
        }
        let kept = try? suspensions?.suspension(at: SuspensionFiles(url: folder))
        log("\(failure) The machine stays suspended.")
        await report(
            .suspended, detail: "\(failure) It stays suspended.", restoreFailure: "\(failure)", suspension: kept)
    }
}
