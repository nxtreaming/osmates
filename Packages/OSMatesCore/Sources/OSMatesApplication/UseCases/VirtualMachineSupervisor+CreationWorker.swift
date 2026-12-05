import Foundation
import OSMatesDomain

// A creation's worker (ADR-0063).
extension VirtualMachineSupervisor {
    func endInstallWorker(of id: VirtualMachineID, name: String) async {
        endingInstalls.insert(id)
        defer { endingInstalls.remove(id) }
        records[id]?.isEnding = true
        // In a task of its own: a cancelled creation's task would end every sleep at once.
        await Task { await self.endWorkers(of: id, name: name) }.value
    }

    private func endWorkers(of id: VirtualMachineID, name: String) async {
        var ended: Int32?
        if let record = records[id], let worker = record.launched ?? record.status.workerProcessIdentifier,
            launcher.isRunning(worker)
        {
            ended = worker
            await end(worker, of: record, name: name)
        }
        if let holder = await library.installWorker(of: id), holder != ended, launcher.isRunning(holder) {
            await forceQuit(
                holder, of: id, name: name,
                because: "osmatesd force-quit a worker that still held \(name)'s staged files.")
        }
    }

    // A worker without a session cannot be asked, and one that does not turn its machine off is not waited for.
    private func end(_ worker: Int32, of record: Record, name: String) async {
        let id = record.spec.id
        let forced = "osmatesd force-quit the worker, which"
        guard let control = record.control else {
            return await forceQuit(worker, of: id, name: name, because: "\(forced) had not checked in.")
        }
        if !record.status.state.isFinal, let failure = await powerOff(control) {
            return await forceQuit(worker, of: id, name: name, because: "\(forced) \(failure)")
        }
        let stopped = records[id]?.stoppedAt ?? .now
        guard await !waitForExit(of: worker, until: stopped + timing.workerExit) else { return }
        let limit = timing.workerExit.spoken
        await forceQuit(
            worker, of: id, name: name, because: "\(forced) had not exited \(limit) after its machine stopped.")
    }

    // Only a force-quit that acted is recorded: a worker that exited meanwhile ended by itself.
    func forceQuit(_ worker: Int32, of id: VirtualMachineID, name: String, because reason: String) async {
        guard await forceQuit(worker) else { return }
        if records[id] != nil {
            update(id) { status in
                status.state = .stopped
                status.detail = reason
            }
        } else {
            append(.state(.stopped, detail: reason), for: id, name: name)
        }
    }

    // Only an agent's session is bound to; its gate turns that into the session's process (ADR-0143).
    public func cloneMachine(_ request: CloneRequest) async throws -> MachineDetails {
        guard !request.boundToSession else {
            throw ServiceError.invalidInput(
                "Only an agent's session binds a clone to itself; name the owner's process.")
        }
        return MachineDetails(try await cloneMachine(request, ownedByRun: false))
    }

    // A throwaway run's clone is owned by this osmatesd, whose end is the run's end; nothing watches it here, as the
    // run ends it (ADR-0124 point 9). No client can ask for that.
    func cloneMachine(_ request: CloneRequest, ownedByRun: Bool) async throws -> MachineConfiguration {
        var request = request.applyingPreset
        let source: MachineConfiguration
        if let name = request.source {
            source = try await library.machine(named: name)
        } else {
            source = try await agentTemplate()
            request.source = source.name
        }
        // What the request names that the organization forbids (ADR-0195), and a source that is not one of its images
        // (ADR-0197).
        let managed = try await policy.managedPolicy()
        if let key = managed.refusal(of: request) ?? managed.refusal(ofMachineFrom: source) {
            throw ServiceError.managed(key, managed)
        }
        // A clone's first start is from its disk, so a sandbox's filter has its policy from the first frame
        // (ADR-0086 decision 1).
        if let preset = request.preset {
            if preset == .agentSandbox {
                try await editions.require(.agentSandbox, .add)
            }
            do {
                request.egress = try preset.egress(from: source.egressPolicy, requested: request.egress)
            } catch {
                throw ServiceError.agentSandbox(machine: request.name, refused: error)
            }
        }
        // A clone is a new machine: its network access, the source's or a preset's, within the organization's from its
        // first start (ADR-0195).
        let inherited = request.egress ?? source.egressPolicy
        if managed.refusal(of: inherited) != nil {
            request.egress = managed.narrowed(inherited)
        }
        try refuseWhileBusy(source.id, name: source.name)
        try await refuseHeldElsewhere(source)
        var owner: MachineOwner?
        if ownedByRun {
            owner =
                processes.owner(identity.processIdentifier)
                ?? MachineOwner(processIdentifier: identity.processIdentifier, startedAt: identity.startedAt)
        } else if let process = request.ownerProcess {
            guard let found = processes.owner(process) else {
                throw ServiceError.invalidSpecification("Process \(process), the clone's owner, is not running.")
            }
            owner = found
        }
        try await library.checkRoom(.clone, for: source)
        try refuseWhileBusy(source.id, name: source.name)
        let clone: MachineConfiguration
        if let name = request.snapshot {
            let snapshot = try await library.snapshot(named: name, of: source)
            clone = try await namingCreations {
                try await library.clone(
                    source, files: library.snapshotFiles(snapshot, of: source), snapshot: snapshot,
                    as: request.name, isEphemeral: request.isEphemeral, owner: owner, ownedByRun: ownedByRun,
                    clipboard: request.clipboard,
                    shares: request.shares, creator: request.creator,
                    preset: request.preset, recording: request.recording, muted: request.muted,
                    egress: request.egress, keepsDisc: request.keepsDisc != false,
                    keepsIdentifier: request.keepsIdentifier, sharesSourceAccess: request.sharesSourceAccess)
            }
        } else if isActive(source.id) {
            // A running machine's disks are cloned as for a snapshot: once its agent, if it answers, has written the
            // guest's cached data to them, and while its vCPUs are paused.
            let control = try runningMachine(source.id)
            let staged = UUID()
            let files = library.stagedClone(of: source, staged)
            do {
                clone = try await namingCreations {
                    try await library.clone(
                        source, files: files, snapshot: nil, as: request.name, isEphemeral: request.isEphemeral,
                        owner: owner, ownedByRun: ownedByRun, clipboard: request.clipboard, shares: request.shares,
                        creator: request.creator,
                        preset: request.preset, recording: request.recording, muted: request.muted,
                        egress: request.egress, keepsDisc: request.keepsDisc != false,
                        keepsIdentifier: request.keepsIdentifier, sharesSourceAccess: request.sharesSourceAccess,
                        staging: { _ = try await control.snapshot(into: files.url, includingMemory: false) })
                }
            } catch {
                await library.discardStagedClone(of: source, staged)
                throw error
            }
            await library.discardStagedClone(of: source, staged)
        } else {
            clone = try await namingCreations {
                try await library.clone(
                    source, files: nil, snapshot: nil, as: request.name, isEphemeral: request.isEphemeral,
                    owner: owner, ownedByRun: ownedByRun, clipboard: request.clipboard, shares: request.shares,
                    creator: request.creator,
                    preset: request.preset, recording: request.recording, muted: request.muted,
                    egress: request.egress, keepsDisc: request.keepsDisc != false,
                    keepsIdentifier: request.keepsIdentifier, sharesSourceAccess: request.sharesSourceAccess)
            }
        }
        if let owner, !ownedByRun {
            watch(owner, of: clone.id)
        }
        countLayout(of: clone)
        append(.created, for: clone.id, name: clone.name, configuration: clone)
        return clone
    }

    // Without its network for this run only: the configuration keeps it (ADR-0078). A change of its hardware is
    // recorded before the start reads it, or finds the machine running. A machine started from a spec file is not
    // checked for room: tests run those on small volumes of their own (ADR-0073).
    // A machine an update marked resumes or starts as any other; memory the update saved that does not load is discarded
    // and the machine starts from its disk (ADR-0093 point 10). The mark goes once the launch is made.
    // A machine's first start on another version of OSMates saves it first, once the start's own refusals are made, and
    // the build is recorded after (ADR-0094).
    // A macOS machine past the framework's two, and any machine past the machines the edition runs at once, is refused
    // once those refusals are made, before anything is saved, or waits in line; one the line hands a place to runs its
    // whole start again (ADR-0104, ADR-0164). An update's bring-back takes back the place the update took away.
    // A macOS machine whose hardware model this Mac does not run is refused after the already-running refusal, before
    // the hold of another build, the update gate, the room check, the snapshot of ADR-0094, a place and the line
    // (ADR-0132). One with the machine identifier of a macOS machine that holds a place is refused as it would take
    // its own, and never waits in line (ADR-0176).
    public func startMachine(named name: String, options: StartOptions) async throws -> VirtualMachineStatus {
        try await startMachine(named: name, options: options, handedOn: false)
    }

    // A firmware update's boots: without a window, a driver pass or ADR-0094's snapshot, which the update's own
    // snapshot holds the state of, and refused when the machine cannot run now rather than queued (ADR-0172).
    func startForFirmwareUpdate(_ machine: MachineConfiguration, job: JobID) async throws -> VirtualMachineStatus {
        try await startMachine(
            named: machine.id.description, options: StartOptions(opensWindow: false), handedOn: false,
            firmwareUpdate: job)
    }

    func startMachine(
        named name: String, options: StartOptions, handedOn: Bool, firmwareUpdate: JobID? = nil
    ) async throws -> VirtualMachineStatus {
        let id = try await library.machine(named: name).id
        cancelGuestRestart(id)
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        var machine = try await library.machine(named: name)
        if options.inRecovery, machine.operatingSystem != .macOS {
            throw ServiceError.recoveryRefused(machine: machine.name, .notMacOS(system: machine.operatingSystem))
        }
        if !handedOn, firmwareUpdate == nil, let waiting = waitingStatus(of: machine) {
            if options.inRecovery { throw ServiceError.recoveryRefused(machine: machine.name, .running) }
            return waiting
        }
        try refuseWhileBusy(machine.id, name: machine.name, except: firmwareUpdate)
        try Self.refuseTemplate(machine)
        try library.checkLimits(of: machine)
        if isActive(machine.id) {
            if options.inRecovery { throw ServiceError.recoveryRefused(machine: machine.name, .running) }
            throw ServiceError.alreadyRunning(machine.id)
        }
        try Self.refuse(options, of: machine)
        try await library.checkHardware(of: machine)
        try await refuseHeldElsewhere(machine)
        // A run of this osmatesd's: no worker of an earlier one rejoins it.
        ownerGone.remove(machine.id)
        try await gate.allowLaunch()
        try await library.checkRoom(.start, for: machine)
        try refuseWhileBusy(machine.id, name: machine.name, except: firmwareUpdate)
        let marked = await library.afterUpdate(of: machine)
        var plan = try await startPlan(machine, options: options, marked: marked)
        let isMacOS = machine.operatingSystem == .macOS
        if handedOn {
            let foreignMacOS = isMacOS ? await foreignPlaces(.macOS, besides: machine.id) : [:]
            if isMacOS, let running = identifierHolder(of: machine.id, foreign: foreignMacOS) {
                throw ServiceError.machineIdentifierInUse(machine: machine.name, running: running)
            }
            reservedPlaces[machine.id] = Place(name: machine.name, isMacOS: isMacOS)
        } else if let refusal = await takePlace(
            for: machine.id, name: machine.name, isMacOS: isMacOS, canWait: firmwareUpdate == nil,
            pastEdition: marked != nil)
        {
            guard options.queue, firmwareUpdate == nil, Self.waitsInLine(refusal) else { throw refusal }
            return enqueueStart(machine, options: options, waitingFor: refusal)
        }
        defer { releasePlace(of: machine.id) }
        let savedFirst = firmwareUpdate == nil ? try await saveBeforeFirstStart(machine, resuming: plan) : nil
        if savedFirst != nil {
            // A revert takes no turn, so one may have ended during the snapshot, with other disks and no suspension.
            try refuseWhileBusy(machine.id, name: machine.name)
            machine = try await library.machine(named: name)
            plan = try await startPlan(machine, options: options, marked: marked)
        }
        var drivers =
            firmwareUpdate == nil
            ? try await saveBeforeDrivers(machine, plan, options: options, savedFirst: savedFirst?.snapshot) : nil
        if let taken = drivers, taken.snapshot.id != savedFirst?.snapshot.id {
            try refuseWhileBusy(machine.id, name: machine.name)
            machine = try await library.machine(named: name)
            plan = try await startPlan(machine, options: options, marked: marked)
            // A revert that ended during the snapshot may have brought the set: the snapshot stays, the pass goes.
            if !driversDue(machine, plan, options: options) {
                drivers = nil
            }
        }
        // One not recorded saves the machine again at its next start.
        try? await library.recordBuild(of: machine.id)
        let status = try await start(
            machine, plan, options: options, marked: marked, savedFirst: savedFirst?.sentence,
            drivers: drivers.map(Self.pass), firmwareUpdate: firmwareUpdate)
        if marked != nil {
            await library.removeAfterUpdate(of: machine)
        }
        return status
    }

    private enum StartPlan {
        case resume(Suspension)
        // Memory the update saved whose record this build cannot read (ADR-0093 point 10).
        case discardUpdatesMemory(reason: String)
        case boot
    }

    // What the start does with a suspension, with its refusals, before anything changes: memory the person saved that
    // cannot be read, a run without the network the machine was suspended with, and a start in macOS Recovery, which
    // discards no saved memory by itself, an update's included (ADR-0237).
    private func startPlan(_ machine: MachineConfiguration, options: StartOptions, marked: AfterUpdate?) async throws
        -> StartPlan
    {
        switch await library.suspension(of: machine) {
        case nil:
            return .boot
        case .some where options.inRecovery:
            throw ServiceError.recoveryRefused(machine: machine.name, .suspended)
        case .saved(let suspension) where machine.engine == .virtualization && suspension.discController == nil:
            if marked?.action == .resume {
                return .discardUpdatesMemory(reason: Self.noDiscController)
            }
            throw ServiceError.suspensionUnreadable(machine.name, reason: Self.noDiscController)
        case .saved(let suspension):
            if options.withoutNetwork, !suspension.withoutNetwork, machine.network != nil {
                throw ServiceError.invalidInput(
                    "\(machine.name) is suspended with its network, and resumes with it unless its saved memory is "
                        + "discarded first.")
            }
            if options.basicDisplay {
                throw ServiceError.invalidInput(
                    "\(machine.name) is suspended with its virtio GPU, and resumes with it unless its saved memory is "
                        + "discarded first.")
            }
            if options.installsDrivers {
                throw ServiceError.invalidInput(
                    "\(machine.name) is suspended; its drivers install when it boots, after its saved memory is "
                        + "discarded.")
            }
            return .resume(suspension)
        case .unreadable(let reason) where marked?.action == .resume:
            return .discardUpdatesMemory(reason: reason)
        case .unreadable(let reason):
            throw ServiceError.suspensionUnreadable(machine.name, reason: reason)
        }
    }

    // Disk-only, as the session's: memory only when the policy saves it and the start resumes a suspension, whose
    // memory is cloned. A snapshot that fails refuses the start, and the build stays unrecorded (ADR-0094).
    private func saveBeforeFirstStart(_ machine: MachineConfiguration, resuming plan: StartPlan) async throws
        -> (snapshot: SnapshotRecord, sentence: String)?
    {
        guard let build, let earlier = machine.buildBefore(build) else { return nil }
        var includingMemory = false
        if case .resume = plan {
            includingMemory = machine.snapshotPolicy.includesMemory
        }
        let snapshot: SnapshotRecord
        do {
            snapshot = try await takeSnapshot(
                of: machine, origin: .beforeUpdate(from: earlier, to: build), includingMemory: includingMemory)
        } catch {
            let refusal =
                "\(machine.name) did not start: OSMates \(build.version) saves a machine before its first start on "
                + "another version, and could not: "
                + ((error as? ServiceError)?.description ?? String(describing: error))
            append(.automaticSnapshotFailed(reason: refusal), for: machine.id, name: machine.name)
            throw ServiceError.snapshotFailed(refusal)
        }
        return (snapshot, "Saved as snapshot \"\(snapshot.name)\" first.")
    }

    // The basic display and the drivers are a Windows machine's on the engine; a throwaway clone may run on the basic
    // display, and installs nothing (ADR-0114).
    private static func refuse(_ options: StartOptions, of machine: MachineConfiguration) throws {
        guard options.basicDisplay || options.installsDrivers else { return }
        if options.basicDisplay, options.installsDrivers {
            throw ServiceError.invalidInput("A start on the basic display installs no drivers.")
        }
        guard machine.engine == .hypervisor, machine.operatingSystem == .windows else {
            let runs = "\(machine.name) runs on \(machine.engine.spoken)"
            let refusal =
                switch (options.basicDisplay, machine.engine) {
                case (true, .virtualization): "\(runs), which has no basic display to start on."
                case (true, .hypervisor): "\(runs); only a Windows machine there has a basic display to start on."
                case (false, _): "\(runs); only a Windows machine on the OSMates engine gets the app's Windows drivers."
                }
            throw ServiceError.invalidInput(refusal)
        }
        if options.installsDrivers, machine.isEphemeral {
            throw ServiceError.invalidInput(
                "\(machine.name) is a throwaway clone, which installs no drivers: it is deleted when it stops.")
        }
    }

    // A library Windows machine on the engine that boots its disk with its virtio GPU, whose record names another set or
    // none and that a revert did not take the set from, or whose start asks (ADR-0114).
    private func driversDue(_ machine: MachineConfiguration, _ plan: StartPlan, options: StartOptions) -> Bool {
        guard machine.engine == .hypervisor, machine.operatingSystem == .windows, !machine.isEphemeral else {
            return false
        }
        if case .resume = plan { return false }
        return WindowsDriverSet.current.isDue(
            record: machine.windowsDrivers, undone: machine.windowsDriversUndone, forced: options.installsDrivers,
            basicDisplay: options.basicDisplay)
    }

    // After ADR-0094's snapshot, which serves when the start took one. A snapshot that fails leaves an automatic start
    // without the drivers, and refuses one that asked for them (ADR-0114).
    private func saveBeforeDrivers(
        _ machine: MachineConfiguration, _ plan: StartPlan, options: StartOptions, savedFirst: SnapshotRecord?
    ) async throws -> (snapshot: SnapshotRecord, set: WindowsDriverSet)? {
        guard driversDue(machine, plan, options: options) else { return nil }
        let set = WindowsDriverSet.current
        if let savedFirst {
            return (savedFirst, set)
        }
        do {
            let snapshot = try await takeSnapshot(
                of: machine, origin: .beforeDrivers(set: set.name, at: .now), includingMemory: false)
            return (snapshot, set)
        } catch {
            let reason = (error as? ServiceError)?.description ?? String(describing: error)
            let failure =
                "OSMates saves \(machine.name) before it installs Windows drivers \(set.name), and could not: \(reason)"
            append(.automaticSnapshotFailed(reason: failure), for: machine.id, name: machine.name)
            guard !options.installsDrivers else {
                throw ServiceError.snapshotFailed("\(machine.name) did not start: \(failure)")
            }
            append(
                .windowsDriversNotInstalled(reason: "the snapshot before them failed: \(reason)", retries: true),
                for: machine.id, name: machine.name)
            return nil
        }
    }

    private static func pass(_ drivers: (snapshot: SnapshotRecord, set: WindowsDriverSet)) -> WindowsDriverPass {
        WindowsDriverPass(
            set: drivers.set.id, name: drivers.set.name, snapshot: drivers.snapshot.id,
            snapshotName: drivers.snapshot.name)
    }

    // A suspended machine resumes as it was saved: its seed stays, and its network, tools share, Rosetta and sound as the
    // save had them (ADR-0064, ADR-0093 point 13, ADR-0134, ADR-0144 point 8).
    private func start(
        _ machine: MachineConfiguration, _ plan: StartPlan, options: StartOptions, marked: AfterUpdate?,
        savedFirst: String?, drivers: WindowsDriverPass?, firmwareUpdate: JobID? = nil
    ) async throws -> VirtualMachineStatus {
        switch plan {
        case .boot:
            return try await coldStart(
                machine, options: options, marked: marked, savedFirst: savedFirst, drivers: drivers,
                firmwareUpdate: firmwareUpdate)
        case .discardUpdatesMemory(let reason):
            try await library.discardSuspension(of: machine)
            noteSuspensionDiscarded(machine.id, name: machine.name)
            let note =
                "Its memory, saved by OSMates \(marked?.version ?? "") for the update, cannot be read by "
                + "OSMates \(build?.version ?? identity.version): \(reason.hasSuffix(".") ? reason : reason + ".") "
                + "The machine started from its disk instead."
            return try await coldStart(
                machine, options: options, startNote: note, marked: marked, savedFirst: savedFirst, drivers: drivers)
        case .resume(let suspension):
            var spec = try await library.startSpec(for: machine)
            spec.savedState = .suspension
            if suspension.withoutNetwork {
                spec.network = nil
            }
            if spec.guestTools != nil {
                spec.setGuestTools(suspension.guestTools ?? true)
                await resetAnswerInRun(of: machine)
            }
            spec.rosetta = suspension.rosetta
            spec.discController = suspension.discController
            return try await launch(
                spec, installation: nil, lock: library.machineLock(of: machine.id), opensWindow: options.opensWindow,
                startNote: "Resumed from memory saved \(suspension.savedAt.formatted(.iso8601)).", afterUpdate: marked,
                savedFirst: savedFirst, savedSound: suspension.frameworkSound)
        }
    }

    // A boot from the disk is a new run: a Linux machine's seed gets the current agent, and a macOS machine the tools
    // share only after a run whose agent never answered (ADR-0093 point 13). A Windows machine may run on its basic
    // display, and its worker installs the driver set a start's snapshot came before (ADR-0114). A machine whose disk
    // has no boot loader has only its disc to boot: without it the firmware finds nothing and the guest stops, so the
    // start is refused with the disc it lacks (ADR-0204). A start in macOS Recovery is no run of the agent's: the
    // answer of the run before it stands (ADR-0237).
    func coldStart(
        _ machine: MachineConfiguration, options: StartOptions, startNote: String? = nil, marked: AfterUpdate? = nil,
        savedFirst: String? = nil, drivers: WindowsDriverPass? = nil, firmwareUpdate: JobID? = nil
    ) async throws -> VirtualMachineStatus {
        try await refreshSeed(of: machine)
        var spec = try await library.startSpec(for: machine)
        let startsFromDisc = await library.startsFromDisc(machine)
        if startsFromDisc {
            guard let disc = spec.discDrives?.first(where: { !$0.required })?.disc else {
                throw ServiceError.nothingToStartFrom(
                    machine: machine.name, disc: library.installerName(of: machine), reason: nil)
            }
            do {
                try await library.checkDiscVolume(disc, for: machine)
            } catch ServiceError.discUnavailable(let name, let reason) {
                throw ServiceError.nothingToStartFrom(machine: machine.name, disc: name, reason: reason)
            }
        }
        if options.withoutNetwork {
            spec.network = nil
        }
        if options.basicDisplay {
            spec.basicDisplay = true
        }
        spec.startsInRecovery = options.inRecovery
        spec.windowsDriverPass = drivers
        if !options.inRecovery {
            await resetAnswerInRun(of: machine)
        }
        return try await launch(
            spec, installation: nil, lock: library.machineLock(of: machine.id), opensWindow: options.opensWindow,
            startNote: startNote, afterUpdate: marked, savedFirst: savedFirst, firmwareUpdate: firmwareUpdate,
            startsFromDisc: startsFromDisc)
    }

    // An imported machine's account, and a clone's made before its first sign-in, is the first user its agent reports
    // signed in, once, when it is a user name of its system's (ADR-0117, ADR-0147 point 3).
    func fillAccount(of id: VirtualMachineID, with user: String) async {
        guard let machine = await library.machine(id: id), machine.account.user.isEmpty,
            machine.operatingSystem.acceptsImportedAccount(user)
        else { return }
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        _ = try? await library.recordAccountUser(user, of: id)
        endTurn(turn)
    }

    // Every launch of a machine that carries first-run tools begins a run, which its agent's answer then marks
    // (ADR-0093 point 13, ADR-0117).
    func resetAnswerInRun(of machine: MachineConfiguration) async {
        guard machine.carriesGuestTools, machine.agentAnsweredInLastRun != false else { return }
        _ = try? await library.recordAgentAnsweredInLastRun(false, of: machine.id)
    }

    // The worker saves the machine and turns it off; its report of the suspension comes before the worker ends
    // (ADR-0064). A throwaway clone has no place for it, and neither has an installation.
    public func suspendMachine(named name: String) async throws -> VirtualMachineStatus {
        let (configuration, record) = try await lookUp(name)
        guard let id = configuration?.id ?? record?.status.id else { throw ServiceError.noSuchMachine(name) }
        cancelGuestRestart(id)
        let machineName = configuration?.name ?? record?.status.name ?? name
        if let configuration, try await endForeign(id, .suspend) {
            return await status(of: configuration)
        }
        if let configuration {
            try refuseWhileBusy(id, name: machineName)
            if configuration.isEphemeral {
                throw ServiceError.cannotSuspend(machineName, reason: "a temporary machine ends when it stops")
            }
            if await isSuspended(configuration) {
                return await status(of: configuration)
            }
            try await library.checkRoom(.memory, for: configuration)
        }
        let control = try await startedMachine(id, allowingPaused: true)
        guard records[id]?.installation == nil, records[id]?.spec.suspension != nil else {
            throw ServiceError.cannotSuspend(machineName, reason: "it has no place to save its memory")
        }
        await keepFinalThumbnail(of: id)
        _ = try await control.suspend()
        _ = try await waitUntilFinal(id, timeout: Self.suspendReportWait)
        if let configuration {
            return await status(of: configuration)
        }
        return records[id]?.status ?? VirtualMachineStatus(id: id, name: machineName, state: .suspended)
    }

    static let suspendReportWait = Duration.seconds(10)

    private func refreshSeed(of machine: MachineConfiguration) async throws {
        if isActive(machine.id) {
            throw ServiceError.alreadyRunning(machine.id)
        }
        try await library.refreshSeed(of: machine)
    }

    public func setMachineBackups(included: Bool) async throws {
        try await library.setMachineBackups(included: included)
    }

    public func deleteMachine(named name: String) async throws {
        if let creation = try await library.creation(named: name) {
            return try await delete(creation)
        }
        let machine = try await library.machine(named: name)
        cancelGuestRestart(machine.id)
        try await remove(machine)
    }

    // A creation that joined the library before the delete reached it goes as a machine.
    private func delete(_ creation: MachineCreation) async throws {
        let id = creation.id
        if let task = activeCreations[id]?.task {
            deletedCreations.insert(id)
            defer { deletedCreations.remove(id) }
            task.cancel()
            if let machine = try? await task.value {
                return try await remove(machine)
            }
            guard try await library.creation(named: creation.name)?.id == id else { return }
        }
        // Marked before the first wait, so that a rejoin or a resume meanwhile finds it going.
        guard !deleting.contains(id) else { throw ServiceError.machineBeingDeleted(creation.name) }
        deleting.insert(id)
        await endInstallWorker(of: id, name: creation.name)
        records[id] = nil
        activeCreations[id] = nil
        interruptions[id] = nil
        pendingInstalls.remove(id)
        thumbnails[id] = nil
        agentWaitsEnded.remove(id)
        let discarded = await library.discardCreation(id, removingPartial: true)
        deleting.remove(id)
        guard discarded else {
            if let machine = try await library.machines().first(where: { $0.id == id }) {
                try await remove(machine)
            }
            return
        }
        append(.deleted, for: id, name: creation.name)
    }
}
