import Foundation
import OSMatesDomain

public actor VirtualMachineSupervisor {
    private struct Record {
        var spec: VirtualMachineSpec
        var status: VirtualMachineStatus
        var sharedNetwork: NetworkLease?
        var control: (any MachineControl)?
        // Its owner exited before its worker checked in.
        var isOrphaned = false
        var stoppedAt: ContinuousClock.Instant?
        // A forced stop asked its worker to power the machine off (ADR-0060).
        var poweringOff = false
    }

    // A creation this supervisor works on, by its job's task or by watching a worker that installs (ADR-0047).
    private struct ActiveCreation {
        var record: MachineCreation
        var step: CreationStep
        var job: JobID?
        var task: Task<MachineConfiguration, any Error>?
    }

    private struct Thumbnail {
        var thumbnail: MachineThumbnail
        var taken: ContinuousClock.Instant
        var saved: ContinuousClock.Instant?
    }

    public struct Timing: Sendable {
        // How long the firmware has to start Windows Setup.
        public var setupBootTimeout: Duration
        // How long the login screen gets to settle before each key, how still it has to stand, and how long the guest
        // gets to sign in after the password.
        public var signInSettle: Duration
        public var signInQuiet: Duration
        public var signInVerification: Duration
        // How long a restarted daemon waits for workers to rejoin before it deletes ephemeral machines without one,
        // and calls an installation without its worker interrupted.
        public var rejoinGrace: Duration
        // How long a thumbnail is served again, and how often one is written into the bundle.
        public var thumbnailReuse: Duration
        public var thumbnailSaving: Duration
        // How long the picture of a machine it stops may take.
        public var finalThumbnail: Duration
        // How long an installation may run, not counting the time its machine waits for room (ADR-0046).
        public var installTimeout: Duration
        // How long a deleted machine's worker gets to end from the machine's stop, before the machine goes anyway.
        public var workerExit: Duration
        // How long ssh's request waits for the guest's agent and an IPv4 address, and the guest for its host keys
        // (ADR-0056).
        public var sshAddressWait: Duration
        public var sshAccess: SSHAccess.Timing
        // Before the force-quit, then before the kill (ADR-0060).
        public var powerOffTimeout: Duration
        public var forceQuitTimeout: Duration
        // ADR-0049's old bound plus a margin, past which a stop that discards the disk is forced (ADR-0060).
        public var stopTimeout: Duration

        public init(
            setupBootTimeout: Duration = .seconds(60), signInSettle: Duration = .seconds(10),
            signInQuiet: Duration = .milliseconds(300),
            signInVerification: Duration = .seconds(20), rejoinGrace: Duration = .seconds(60),
            thumbnailReuse: Duration = .seconds(2), thumbnailSaving: Duration = .seconds(30),
            finalThumbnail: Duration = .seconds(2), installTimeout: Duration = .seconds(2 * 60 * 60),
            workerExit: Duration = .seconds(10), sshAddressWait: Duration = .seconds(30),
            sshAccess: SSHAccess.Timing = SSHAccess.Timing(), powerOffTimeout: Duration = .seconds(5),
            forceQuitTimeout: Duration = VirtualMachineRunner.longestTermination + .seconds(5),
            stopTimeout: Duration = VirtualMachineRunner.longestShutDown + .seconds(15)
        ) {
            self.sshAddressWait = sshAddressWait
            self.sshAccess = sshAccess
            self.setupBootTimeout = setupBootTimeout
            self.signInSettle = signInSettle
            self.signInQuiet = signInQuiet
            self.signInVerification = signInVerification
            self.rejoinGrace = rejoinGrace
            self.thumbnailReuse = thumbnailReuse
            self.thumbnailSaving = thumbnailSaving
            self.finalThumbnail = finalThumbnail
            self.installTimeout = installTimeout
            self.workerExit = workerExit
            self.powerOffTimeout = powerOffTimeout
            self.forceQuitTimeout = forceQuitTimeout
            self.stopTimeout = stopTimeout
        }
    }

    private let networks: any NetworkProvider
    private let launcher: any WorkerLauncher
    private let library: MachineLibrary
    private let processes: any ProcessMonitor
    private let identity: (processIdentifier: Int32, version: String, startedAt: Date)
    private let timing: Timing
    private var records: [VirtualMachineID: Record] = [:]
    private var events: [VirtualMachineEvent] = []
    private var lastSequence: UInt64 = 0
    // The machines a setting change is under way for, with the changes that wait their turn.
    private var changeWaiters: [VirtualMachineID: [CheckedContinuation<Void, Never>]] = [:]
    private var activeCreations: [VirtualMachineID: ActiveCreation] = [:]
    // Why recorded creations that nothing works on stopped.
    private var interruptions: [VirtualMachineID: CreationInterruption] = [:]
    // Installations a previous daemon left, whose workers may still rejoin.
    private var pendingInstalls: Set<VirtualMachineID> = []
    // Creations a resume has claimed, with its job, until their task runs.
    private var claimedResumes: [VirtualMachineID: JobID?] = [:]
    private var thumbnails: [VirtualMachineID: Thumbnail] = [:]
    private var reporters: [VirtualMachineID: AsyncStream<CreationStep>.Continuation] = [:]
    // The layout of each library machine's disk image, counted off the request path, and the count under way
    // (ADR-0053).
    private var layouts: [VirtualMachineID: DiskLayout] = [:]
    private var layoutCounts: [VirtualMachineID: UUID] = [:]
    // Machines whose disk a job compacts, with the job, machines being reverted, and machines a delete holds until it
    // trashes them: each refuses the others' work.
    private var compacting: [VirtualMachineID: JobID] = [:]
    private var reverting: Set<VirtualMachineID> = []
    private var deleting: Set<VirtualMachineID> = []

    static let retainedEvents = 2000

    public init(
        networks: any NetworkProvider,
        launcher: any WorkerLauncher,
        library: MachineLibrary,
        processes: any ProcessMonitor,
        processIdentifier: Int32,
        version: String,
        startedAt: Date = .now,
        timing: Timing = Timing()
    ) {
        self.networks = networks
        self.launcher = launcher
        self.library = library
        self.processes = processes
        self.timing = timing
        identity = (processIdentifier, version, startedAt)
    }

    // Picks up what a previous daemon left: owners to watch, ephemeral machines whose worker did not rejoin, and
    // creations. An installation goes on if its worker rejoins; a copy cut off needs its file again (ADR-0047).
    public func resume() async {
        let machines = (try? await library.machines()) ?? []
        for machine in machines {
            if let owner = machine.owner {
                watch(owner, of: machine.id)
            }
        }
        let ephemeral = machines.filter(\.isEphemeral).map(\.id)
        // A creation that failed stays interrupted by its own failure.
        for creation in (try? await library.creations()) ?? [] where creation.failure == nil {
            if creation.needsInstallationFile {
                interrupt(creation, .installationFileNeeded(creation.installationFile?.name ?? creation.name))
            } else if creation.phase == .install, records[creation.id] == nil {
                pendingInstalls.insert(creation.id)
            }
        }
        guard !ephemeral.isEmpty || !pendingInstalls.isEmpty else { return }
        Task {
            try? await Task.sleep(for: timing.rejoinGrace)
            for id in ephemeral {
                await removeIfEphemeral(id)
            }
            await interruptStoppedInstalls()
        }
    }

    private func interruptStoppedInstalls() async {
        let creations = (try? await library.creations()) ?? []
        for id in pendingInstalls where activeCreations[id] == nil {
            if let creation = creations.first(where: { $0.id == id }) {
                interrupt(creation, .installerStopped)
            }
        }
        pendingInstalls = []
    }

    private func interrupt(_ creation: MachineCreation, _ interruption: CreationInterruption) {
        interruptions[creation.id] = interruption
        append(.creationInterrupted(interruption), for: creation.id, name: creation.name)
    }

    // The creations a restarted daemon goes on with by itself: those downloading, verifying or unpacking.
    public func resumableCreations() async -> [String] {
        let creations = (try? await library.creations()) ?? []
        return creations.filter { creation in
            creation.phase != .install && !creation.needsInstallationFile && creation.failure == nil
                && !isWorkedOn(creation.id) && interruptions[creation.id] == nil
        }
        .map(\.name)
    }

    private func update(_ id: VirtualMachineID, _ change: (inout VirtualMachineStatus) -> Void) {
        guard var record = records[id] else { return }
        let before = record.status
        change(&record.status)
        if record.status.state != .paused {
            record.status.pauseReason = nil
        }
        if record.status.state != .stopping {
            record.status.shutdownWait = nil
        }
        record.status.updatedAt = .now
        if record.status.state.isFinal, !before.state.isFinal {
            record.stoppedAt = .now
        }
        records[id] = record
        let after = record.status
        if after.state != before.state || after.detail != before.detail {
            append(.state(after.state, detail: after.detail), for: id, name: after.name)
        }
        if after.state.isFinal, !before.state.isFinal {
            Task {
                await removeIfEphemeral(id)
                await countLayoutAfterStop(of: id)
            }
        }
    }

    private func append(_ kind: VirtualMachineEvent.Kind, for id: VirtualMachineID, name: String) {
        lastSequence += 1
        events.append(VirtualMachineEvent(sequence: lastSequence, machine: id, name: name, kind: kind))
        if events.count > Self.retainedEvents {
            events.removeFirst(events.count - Self.retainedEvents)
        }
    }

    // A paused machine shows its screen, but whatever needs its guest to answer is refused with the reason.
    private func runningMachine(_ id: VirtualMachineID, allowingPaused: Bool = false) throws -> any MachineControl {
        reapExitedWorkers()
        guard let record = records[id], !record.status.state.isFinal else { throw ServiceError.unknownMachine(id) }
        if record.status.state == .paused, !allowingPaused {
            throw ServiceError.machinePaused(id, record.status.detail ?? "it waits for its host")
        }
        guard record.status.state == .running || record.status.state == .paused, let control = record.control else {
            throw ServiceError.workerNotReady(id)
        }
        return control
    }

    // Waits while the machine starts, as it does right after a start or a revert.
    private func startedMachine(_ id: VirtualMachineID, allowingPaused: Bool = false) async throws
        -> any MachineControl
    {
        let deadline = ContinuousClock.now + Self.startTimeout
        while records[id]?.status.state == .starting, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            reapExitedWorkers()
        }
        return try runningMachine(id, allowingPaused: allowingPaused)
    }

    static let startTimeout = Duration.seconds(30)

    private func controllableMachine(_ id: VirtualMachineID, allowingPaused: Bool = false) async throws
        -> any MachineControl
    {
        let control = try await startedMachine(id, allowingPaused: allowingPaused)
        guard records[id]?.spec.display != nil else { throw ServiceError.displayUnavailable(id) }
        return control
    }

    private func reapExitedWorkers() {
        for (id, record) in records where !record.status.state.isFinal {
            guard let worker = record.status.workerProcessIdentifier, !launcher.isRunning(worker) else { continue }
            update(id) { status in
                if record.poweringOff {
                    status.state = .stopped
                    status.detail = "Powered off; the worker did not answer and was force-quit."
                } else {
                    status.state = .failed
                    status.detail = "The worker exited without reporting a final state."
                }
            }
        }
    }

    private func isActive(_ id: VirtualMachineID) -> Bool {
        reapExitedWorkers()
        return records[id].map { !$0.status.state.isFinal } ?? false
    }

    // MARK: - Owners and ephemeral machines (ADR-0033)

    private func watch(_ owner: MachineOwner, of id: VirtualMachineID) {
        processes.watch(owner) { [weak self] in
            Task { await self?.ownerExited(id) }
        }
    }

    private func ownerExited(_ id: VirtualMachineID) async {
        guard isActive(id) else { return await removeIfEphemeral(id) }
        guard let worker = records[id]?.status.workerProcessIdentifier else {
            // A machine still starting has no worker to stop yet; it is stopped when its worker checks in.
            records[id]?.isOrphaned = true
            return
        }
        if await isEphemeral(id) {
            _ = try? await stopDiscarding(id)
            return
        }
        update(id) { $0.state = .stopping }
        await launcher.terminate(worker)
    }

    private func isEphemeral(_ id: VirtualMachineID) async -> Bool {
        (try? await library.machines().first { $0.id == id })?.isEphemeral ?? false
    }

    private func removeIfEphemeral(_ id: VirtualMachineID) async {
        guard !isActive(id), let machine = try? await library.machines().first(where: { $0.id == id }),
            machine.isEphemeral
        else { return }
        try? await remove(machine)
    }

    // The machine takes no other work while its worker ends, and goes only if nothing started it meanwhile.
    private func remove(_ machine: MachineConfiguration) async throws {
        if isActive(machine.id) {
            throw ServiceError.machineRunning(machine.name)
        }
        try refuseWhileBusy(machine.id, name: machine.name)
        deleting.insert(machine.id)
        defer { deleting.remove(machine.id) }
        await waitForWorker(of: machine.id)
        if isActive(machine.id) {
            throw ServiceError.machineRunning(machine.name)
        }
        try await library.delete(machine)
        records[machine.id] = nil
        thumbnails[machine.id] = nil
        forgetLayout(of: machine.id)
        append(.deleted, for: machine.id, name: machine.name)
    }

    // A worker may hold its machine's files for a moment after it reports the machine stopped; APFS would free them
    // at its exit, outside the trash. One that keeps its window lets go of them then and stays, so the wait runs from
    // the stop (ADR-0053).
    private func waitForWorker(of id: VirtualMachineID) async {
        guard let record = records[id], let worker = record.status.workerProcessIdentifier else { return }
        let deadline = (record.stoppedAt ?? .now) + timing.workerExit
        while launcher.isRunning(worker), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}

extension VirtualMachineSupervisor: VirtualMachineService {
    public func status() async throws -> ServiceStatus {
        ServiceStatus(
            processIdentifier: identity.processIdentifier,
            startedAt: identity.startedAt,
            version: identity.version,
            sharedNetworks: await networks.networkNames(),
            host: library.host
        )
    }

    public func start(_ spec: VirtualMachineSpec) async throws -> VirtualMachineStatus {
        do {
            try spec.validate()
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        try library.checkShares(spec.shares ?? [])
        if isActive(spec.id) {
            throw ServiceError.alreadyRunning(spec.id)
        }
        try refuseWhileBusy(spec.id, name: spec.name)
        let status = VirtualMachineStatus(id: spec.id, name: spec.name, state: .starting, display: spec.display)
        records[spec.id] = Record(spec: spec, status: status)
        append(.state(.starting, detail: nil), for: spec.id, name: spec.name)
        do {
            try await launcher.launch(spec.id)
        } catch {
            update(spec.id) { status in
                status.state = .failed
                status.detail = String(describing: error)
            }
            throw ServiceError.launchFailed(String(describing: error))
        }
        return records[spec.id]?.status ?? status
    }

    // An ephemeral machine's stop is forced once it outlasts ADR-0049's old bound (ADR-0060).
    public func stop(_ id: VirtualMachineID, force: Bool) async throws {
        if force {
            return try await powerOff(id)
        }
        try await requestStop(id)
        if await isEphemeral(id) {
            Task { _ = await self.forceUnlessStopped(id) }
        }
    }

    private func requestStop(_ id: VirtualMachineID) async throws {
        reapExitedWorkers()
        guard let record = records[id], !record.status.state.isFinal else { throw ServiceError.unknownMachine(id) }
        guard let worker = record.status.workerProcessIdentifier else { throw ServiceError.workerNotReady(id) }
        // A stopped machine shows the screen it had last.
        await keepFinalThumbnail(of: id)
        update(id) { $0.state = .stopping }
        await launcher.terminate(worker)
    }

    private func powerOff(_ id: VirtualMachineID) async throws {
        reapExitedWorkers()
        guard let record = records[id], !record.status.state.isFinal else { throw ServiceError.unknownMachine(id) }
        guard let worker = record.status.workerProcessIdentifier, let control = record.control else {
            throw ServiceError.workerNotReady(id)
        }
        if case .macOS(let boot) = record.spec.boot, boot.restoreImage != nil {
            throw ServiceError.controlFailed(
                "\(record.spec.name) is installing macOS; stop it without --force to cancel the installation.")
        }
        await keepFinalThumbnail(of: id)
        records[id]?.poweringOff = true
        update(id) { $0.state = .stopping }
        await forcePowerOff(control, worker: worker)
    }

    // The worker turns the machine off at once. One that does not answer in time is force-quit, whose SIGTERM it
    // answers as a forced stop within its own bound, and killed once it outlasts that, as launchd does (ADR-0060).
    private nonisolated func forcePowerOff(_ control: any MachineControl, worker: Int32) async {
        do {
            try await withDeadline(timing.powerOffTimeout) { try await control.powerOff() }
            return
        } catch {
            await launcher.forceTerminate(worker)
        }
        let deadline = ContinuousClock.now + timing.forceQuitTimeout
        while launcher.isRunning(worker), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        if launcher.isRunning(worker) {
            await launcher.kill(worker)
        }
    }

    // A machine whose disk is thrown away or replaced stops as any stop does, so that Windows' shutdown writes the
    // shares, and is forced only past ADR-0049's old bound. False when it still runs then.
    private func stopDiscarding(_ id: VirtualMachineID) async throws -> Bool {
        try await requestStop(id)
        return await forceUnlessStopped(id)
    }

    private func forceUnlessStopped(_ id: VirtualMachineID) async -> Bool {
        if await waitUntilFinal(id, timeout: timing.stopTimeout) { return true }
        try? await powerOff(id)
        return await waitUntilFinal(id, timeout: .seconds(10))
    }

    // The worker holds or lets go of the guest and reports the state; it refuses to resume a hold of the host's
    // (ADR-0048).
    public func pause(_ id: VirtualMachineID) async throws {
        try await startedMachine(id, allowingPaused: true).pause()
    }

    public func resume(_ id: VirtualMachineID) async throws {
        guard records[id]?.status.state == .paused else {
            _ = try runningMachine(id)
            throw ServiceError.notPaused(id)
        }
        try await startedMachine(id, allowingPaused: true).resume()
    }

    public func virtualMachines() async throws -> [VirtualMachineStatus] {
        reapExitedWorkers()
        var statuses = records.values.map(\.status)
        for machine in try await library.machines() where records[machine.id] == nil {
            statuses.append(
                VirtualMachineStatus(id: machine.id, name: machine.name, state: .stopped, display: machine.display))
        }
        return statuses.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // A machine of the library, or one from a spec file while it runs, by name or id.
    private func lookUp(_ name: String) async throws -> (configuration: MachineConfiguration?, record: Record?) {
        reapExitedWorkers()
        let configuration = try await library.machines().first {
            $0.name == name || $0.id.description.caseInsensitiveCompare(name) == .orderedSame
        }
        let record =
            configuration.flatMap { records[$0.id] }
            ?? records.values.first {
                !$0.status.state.isFinal
                    && ($0.status.name == name || $0.status.id.description.caseInsensitiveCompare(name) == .orderedSame)
            }
        return (configuration, record)
    }

    public func info(of name: String) async throws -> MachineInfo {
        let (configuration, record) = try await lookUp(name)
        let stopped = configuration.map {
            VirtualMachineStatus(id: $0.id, name: $0.name, state: .stopped, display: $0.display)
        }
        guard let status = record?.status ?? stopped else { throw ServiceError.noSuchMachine(name) }
        var info = MachineInfo(status: status, configuration: configuration)
        if let configuration {
            info.snapshots = try await library.snapshots(of: configuration)
            info.disk = await library.diskUsage(of: configuration)
            info.disk?.layout = layouts[configuration.id]
            info.compaction = compacting[configuration.id]
            if layouts[configuration.id] == nil, !isActive(configuration.id), !isBusy(configuration.id) {
                countLayout(of: configuration)
            }
        }
        if let record, record.status.state == .running || record.status.state == .paused, let control = record.control {
            if record.spec.display != nil {
                info.display = try? await control.displayState()
            }
            info.agent = await control.agentStatus()
            info.shares = try? await control.shares()
            do {
                info.clipboard = try await control.clipboardStatus()
            } catch {
                info.clipboard = Self.clipboard(record.spec.clipboard ?? .off, unavailable: String(describing: error))
            }
        } else if let configuration {
            info.clipboard = Self.clipboard(configuration.clipboard, unavailable: "The machine is not running.")
        }
        return info
    }

    private static func clipboard(_ sharing: ClipboardSharing, unavailable reason: String) -> ClipboardStatus {
        ClipboardStatus(sharing: sharing, channel: sharing == .off ? .off : .unavailable(reason))
    }

    // MARK: - Settings that change while a machine runs (ADR-0045)

    // The worker applies the change first, so a change it refuses is not recorded either. A machine's changes go one
    // at a time, each checked against what the one before left.
    public func change(_ change: MachineSettingChange, of name: String) async throws -> MachineInfo {
        let (configuration, record) = try await lookUp(name)
        guard let id = configuration?.id ?? record?.status.id else {
            if let creation = try await library.creation(named: name) {
                throw ServiceError.creationExists(creation.name, interrupted: !isWorkedOn(creation.id))
            }
            throw ServiceError.noSuchMachine(name)
        }
        // An install worker's machine joins the library from its staged configuration, which a change would miss.
        guard !isWorkedOn(id) else {
            throw ServiceError.creationExists(record?.status.name ?? name, interrupted: false)
        }
        if changeWaiters[id] == nil {
            changeWaiters[id] = []
        } else {
            await withCheckedContinuation { changeWaiters[id, default: []].append($0) }
        }
        defer {
            if let next = changeWaiters[id]?.first {
                changeWaiters[id]?.removeFirst()
                next.resume()
            } else {
                changeWaiters[id] = nil
            }
        }
        try await apply(change, of: name)
        return try await info(of: name)
    }

    private func apply(_ change: MachineSettingChange, of name: String) async throws {
        let (configuration, record) = try await lookUp(name)
        guard configuration != nil || record?.status.state.isFinal == false else {
            throw ServiceError.noSuchMachine(name)
        }
        guard let current = configuration.map(library.spec(for:)) ?? record?.spec else {
            throw ServiceError.noSuchMachine(name)
        }
        do {
            try change.validate(for: current)
        } catch let error as ClipboardError {
            throw ServiceError.clipboardNotOnThisGuest(error.description)
        } catch let error as SharedFolderError {
            throw ServiceError.invalidShare(error.description)
        } catch let error as ShortcutProfileError {
            throw ServiceError.shortcutsNotOnThisGuest(error.description)
        }
        if case .share(let share) = change {
            try library.checkShares([share])
        }
        // A paused machine's worker takes the change at once, and its guest sees it once it runs (ADR-0046).
        if let record, !record.status.state.isFinal {
            guard record.status.state == .running || record.status.state == .paused, let control = record.control
            else { throw ServiceError.workerNotReady(record.status.id) }
            try await control.apply(change)
            if var spec = records[record.status.id]?.spec {
                change.apply(to: &spec)
                records[record.status.id]?.spec = spec
            }
        }
        if let configuration {
            try await library.record(change, for: configuration)
        }
    }

    public func screenshot(of id: VirtualMachineID) async throws -> Screenshot {
        try await machineShowingItsScreen(id).screenshot(maxPixelSize: nil)
    }

    public func displayState(of id: VirtualMachineID) async throws -> DisplayState {
        try await machineShowingItsScreen(id).displayState()
    }

    // A paused machine shows its screen, and so does one whose stop waits for Windows, as Windows' update screen says
    // how far it is (ADR-0060).
    private func machineShowingItsScreen(_ id: VirtualMachineID) async throws -> any MachineControl {
        reapExitedWorkers()
        if let record = records[id], record.status.state == .stopping, record.status.shutdownWait != nil,
            let control = record.control
        {
            guard record.spec.display != nil else { throw ServiceError.displayUnavailable(id) }
            return control
        }
        return try await controllableMachine(id, allowingPaused: true)
    }

    public func waitForDisplay(of id: VirtualMachineID, until condition: DisplayCondition, timeout: Duration)
        async throws -> DisplayWait
    {
        guard timeout >= .zero, timeout <= Self.maximumDisplayWait else {
            throw ServiceError.invalidInput("A wait for the display lasts at most \(Self.maximumDisplayWait).")
        }
        return try await controllableMachine(id).waitForDisplay(condition, timeout: timeout)
    }

    static let maximumDisplayWait = Duration.seconds(300)

    // The worker checks the points against what the display shows when the actions run (ADR-0044).
    public func perform(_ actions: [InputAction], on id: VirtualMachineID) async throws {
        let control = try await controllableMachine(id)
        do {
            for action in actions {
                try action.validate()
            }
        } catch {
            throw ServiceError.invalidInput(String(describing: error))
        }
        try await control.perform(actions)
    }

    // MARK: - Display (ADR-0044)

    public func resizeDisplay(of name: String, width: Int, height: Int, scale: Int?) async throws
        -> DisplayResizeResult
    {
        reapExitedWorkers()
        let configuration = try? await library.machine(named: name)
        let active =
            configuration.flatMap { records[$0.id] }.flatMap { $0.status.state.isFinal ? nil : $0 }
            ?? records.values.first {
                !$0.status.state.isFinal
                    && ($0.status.name == name || $0.status.id.description.caseInsensitiveCompare(name) == .orderedSame)
            }
        guard let spec = active?.spec ?? configuration.map(library.spec(for:)) else {
            throw ServiceError.noSuchMachine(name)
        }
        guard let current = spec.display else { throw ServiceError.displayUnavailable(spec.id) }
        // A Virtualization.framework display keeps the scale and density its window gave it (ADR-0048).
        if spec.boot.engine == .virtualization, let scale, scale != current.scale {
            throw ServiceError.invalidInput(
                "\(spec.name) runs on Virtualization.framework, whose window sets its scale; resize it without a scale."
            )
        }
        let display = DisplaySpec(
            width: width, height: height, scale: scale ?? current.scale,
            pixelsPerInch: spec.guestSystem == .macOS ? current.macPixelsPerInch : nil)
        do {
            try display.validate(engine: spec.boot.engine, system: spec.guestSystem)
        } catch {
            throw ServiceError.invalidInput(String(describing: error))
        }
        guard let active else {
            guard let configuration else { throw ServiceError.noSuchMachine(name) }
            try await library.setDisplay(display, of: configuration)
            // A stopped machine's record says what it starts with.
            records[configuration.id]?.spec.display = display
            records[configuration.id]?.status.display = display
            return DisplayResizeResult(display: display, outcome: .pending(reason: .machineStopped))
        }
        let id = active.spec.id
        let control = try await startedMachine(id)
        let result = try await control.resizeDisplay(display)
        // The machine keeps a display it shows or waits to show; its status keeps the size shown until the guest shows
        // another.
        switch result.outcome {
        case .failed: return result
        case .shown: records[id]?.status.display = display
        case .pending: records[id]?.status.display?.scale = display.scale
        }
        records[id]?.spec.display = display
        if let configuration {
            try await library.setDisplay(display, of: configuration)
        }
        return result
    }

    // The worker reports a display the guest shows that the machine's rule takes; the machine keeps it.
    private func displayShows(_ shown: DisplaySpec, on id: VirtualMachineID) async {
        guard let record = records[id], record.spec.display != nil else { return }
        let current = record.spec.display
        guard (try? shown.validate(engine: record.spec.boot.engine, system: record.spec.guestSystem)) != nil else {
            return
        }
        records[id]?.status.display = shown
        guard shown != current else { return }
        records[id]?.spec.display = shown
        guard let configuration = try? await library.machines().first(where: { $0.id == id }) else { return }
        try? await library.setDisplay(shown, of: configuration)
    }

    public func guest(_ request: GuestRequest, in id: VirtualMachineID) async throws -> GuestReply {
        do {
            try request.validate()
        } catch {
            throw ServiceError.invalidGuestRequest(String(describing: error))
        }
        return try await startedMachine(id, allowingPaused: request.continuesAProcess).guest(request)
    }

    // MARK: - Signing in (ADR-0034)

    public func signIn(_ name: String, assumingLocked: Bool) async throws -> Verification {
        let machine = try await library.machine(named: name)
        guard machine.operatingSystem != .linux else {
            throw ServiceError.invalidInput("Linux machines from the library have no password to sign in with.")
        }
        guard let password = try await library.password(of: machine) else {
            throw ServiceError.noPassword(machine: machine.name)
        }
        guard USKeyboardLayout.canType(password) else {
            throw ServiceError.invalidInput("The password has characters a US keyboard layout cannot type.")
        }
        let control = try await controllableMachine(machine.id)
        let before = try? await session(of: control)
        // A password typed at an unlocked screen goes to whatever has the keyboard, so nothing is typed on a guess.
        switch before?.isSignedIn {
        case true?:
            return Verification(.verified, "\(before?.user ?? machine.account.user) is already signed in.")
        case nil where before != nil && !assumingLocked:
            return Verification(
                .unverified,
                "Nothing was typed: \(before?.user ?? machine.account.user) is signed in, and the guest cannot tell "
                    + "whether its screen is locked. If it shows the lock screen, say that it is locked.")
        default:
            break
        }
        if let before, before.isGraphical, before.user == nil, !before.showsLoginScreen {
            return Verification(.unverified, "Nothing was typed: the guest shows no login screen yet; try again soon.")
        }
        // A key lifts the lock screen's curtain and wakes a sleeping display; Control types nothing. Keys that come
        // while the login screen still draws itself, or while the curtain lifts, are lost, which a Windows that has
        // just started shows for seconds. The screen's frames tell when it stands still. A still interval is shorter
        // than a caret's blink.
        _ = try await control.waitForDisplay(.stable(quiet: timing.signInQuiet), timeout: timing.signInSettle)
        let lifting = try await control.displayState().frame
        try await control.perform([.press(Keystroke(.control))])
        _ = try await control.waitForDisplay(.changed(since: lifting), timeout: timing.signInSettle)
        _ = try await control.waitForDisplay(.stable(quiet: timing.signInQuiet), timeout: timing.signInSettle)
        try await control.perform([.type(password), .press(Keystroke(.return))])
        guard let before else {
            return Verification(.unverified, "The password was typed; the guest agent cannot tell who is signed in.")
        }
        let deadline = ContinuousClock.now + timing.signInVerification
        while ContinuousClock.now < deadline {
            if let state = try? await session(of: control), state.user != nil, !state.showsLoginScreen {
                let user = state.user ?? machine.account.user
                switch state.isLocked {
                case false?:
                    return Verification(.verified, "The guest agent reports \(user) signed in.")
                case nil where before.isSignedIn == false:
                    return Verification(.verified, "The guest agent reports \(user) signed in at the login screen.")
                case nil:
                    return Verification(
                        .unverified, "The password was typed; the guest cannot tell whether its screen unlocked.")
                case true?:
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        return Verification(.failed, "The guest agent still reports no one signed in; the password may be wrong.")
    }

    private func session(of control: any MachineControl) async throws -> GuestSessionState {
        guard case .session(let state) = try await control.guest(.sessionState) else {
            throw ServiceError.controlFailed("The worker sent an unexpected reply to a session request.")
        }
        return state
    }

    public func setPassword(_ password: String, of name: String) async throws {
        try await library.setPassword(password, of: library.machine(named: name))
    }

    // MARK: - SSH (ADR-0056)

    // A running library machine, its key authorized for the account and its guest's host keys pinned at the first
    // request and checked at every later one, with the names and files ssh needs. Nothing connects to the guest here.
    public func sshEndpoint(of name: String, user: String?, renewHostKey: Bool) async throws -> SSHEndpoint {
        let (configuration, record) = try await lookUp(name)
        guard let machine = configuration else {
            guard record != nil else { throw ServiceError.noSuchMachine(name) }
            throw ServiceError.sshUnavailable(
                "\(name) was started from a spec file; ssh reaches the library's machines only.")
        }
        let user = user ?? machine.account.user
        guard Self.isAccountName(user) else {
            throw ServiceError.invalidInput("\"\(GuestText.printable(user))\" is not an account name.")
        }
        try refuseWhileBusy(machine.id, name: machine.name)
        switch records[machine.id]?.status.state {
        case .starting?, .running?, .paused?:
            break
        default:
            throw ServiceError.sshUnavailable(
                "\(machine.name) is not running. Start it with `osmates vm start \(machine.name)`.")
        }
        let id = machine.id
        _ = try await startedMachine(id)
        let info: GuestInfo
        do {
            info = try await readyGuest(id, timeout: timing.sshAddressWait)
        } catch ServiceError.guestAgentUnavailable(let reason) {
            throw ServiceError.sshUnavailable(
                "OSMates sets up ssh to \(machine.name) through its guest agent, which does not answer: \(reason)")
        }
        let addresses = SSHRoute.ipv4(info.addresses)
        guard !addresses.isEmpty else {
            throw ServiceError.sshUnavailable(
                "\(machine.name) has no IPv4 address after \(timing.sshAddressWait.components.seconds) seconds; its "
                    + "network may not be up yet.")
        }
        let key = try await library.sshKey(of: machine)
        let access = SSHAccess(machine: machine.name, system: machine.operatingSystem, timing: timing.sshAccess) {
            request in try await self.guest(request, in: id)
        }
        let home = try await access.authorize("\(key.line) osmates \(machine.name)", as: user)
        // A renewal replaces the pin whatever it holds, even one that cannot be read.
        let pinned = renewHostKey ? nil : try await library.pinnedHostKeys(of: machine)
        let keys = try await access.hostKeys(toPin: pinned == nil)
        switch SSHHostKeyPin.check(pinned: pinned, read: keys) {
        case .unpinned:
            try await library.pin(keys, for: machine)
        case .matches:
            break
        case .changed:
            throw ServiceError.sshHostKeyChanged(machine.name)
        }
        let names = try await library.writeSSHConfiguration()
        return SSHEndpoint(
            name: machine.name, hostName: names[id]?.hostName ?? SSHHostNames.qualified(machine.name),
            system: machine.operatingSystem, home: home, addresses: addresses,
            configuration: library.sshConfiguration)
    }

    // ssh's %r, or --user: the guest's account database says whether the account exists.
    private static func isAccountName(_ user: String) -> Bool {
        !user.isEmpty && user.utf8.count <= 256
            && !user.unicodeScalars.contains {
                $0.properties.generalCategory == .control || $0.properties.isWhitespace
            }
    }

    // MARK: - Creations (ADR-0047)

    public func templates() async throws -> [MachineTemplate] {
        library.templates
    }

    public func latestRestoreImage() async throws -> RestoreImage {
        try await library.latestRestoreImage()
    }

    public func inspectInstallationFile(_ file: HandedFile, for template: String) async throws
        -> InstallationFileInfo
    {
        try await library.inspect(file, for: template)
    }

    public func storageEstimate(template: String, diskSize: UInt64, file: InstallationFileInfo?) async throws
        -> StorageEstimate
    {
        try await library.estimate(template: template, diskSize: diskSize, file: file)
    }

    // Creations with their state, which `library()` lists.
    public func creations() async throws -> [CreationStatus] {
        try await library.creations().map(status(of:))
    }

    private func status(of creation: MachineCreation) -> CreationStatus {
        var status = recordedStatus(of: creation)
        if case .inProgress = status.state {
            status.pauseReason = installationPause(of: creation.id)
        }
        return status
    }

    // An installation whose machine waits for room on the host's volume says so, and goes on with it (ADR-0046).
    private func installationPause(of id: VirtualMachineID) -> String? {
        guard let status = records[id]?.status, status.state == .paused else { return nil }
        return status.detail
    }

    private func recordedStatus(of creation: MachineCreation) -> CreationStatus {
        if let active = activeCreations[creation.id] {
            return CreationStatus(creation: active.record, state: .inProgress(step: active.step, job: active.job))
        }
        if let job = claimedResumes[creation.id] {
            return CreationStatus(creation: creation, state: .inProgress(step: .preparing, job: job))
        }
        if let failure = creation.failure {
            return CreationStatus(creation: creation, state: .interrupted(.failed(failure)))
        }
        if pendingInstalls.contains(creation.id) {
            return CreationStatus(creation: creation, state: .inProgress(step: installing(creation), job: nil))
        }
        let interruption =
            interruptions[creation.id]
            ?? (creation.needsInstallationFile
                ? .installationFileNeeded(creation.installationFile?.name ?? creation.name)
                : creation.phase == .install ? .installerStopped : .failed("osmatesd stopped while it worked on it."))
        return CreationStatus(creation: creation, state: .interrupted(interruption))
    }

    private func installing(_ creation: MachineCreation) -> CreationStep {
        creation.request.image == RestoreImage.catalogID ? .installingMacOS(fraction: 0) : .installingWindows
    }

    // The library's machines with the names ssh reaches them by, machines from spec files, and creations, with a
    // worker that installs a system shown as its creation.
    public func library() async throws -> LibraryListing {
        reapExitedWorkers()
        let creations = try await creations()
        let creating = Set(creations.map(\.id))
        let configurations = try await library.machines()
        let known = Set(configurations.map(\.id))
        let ssh = await library.sshNames(of: configurations)
        var machines = configurations.map { configuration in
            ListedMachine(
                status: records[configuration.id]?.status
                    ?? VirtualMachineStatus(
                        id: configuration.id, name: configuration.name, state: .stopped, display: configuration.display),
                configuration: configuration, compaction: compacting[configuration.id], ssh: ssh[configuration.id])
        }
        machines += records.values.filter { !known.contains($0.status.id) && !creating.contains($0.status.id) }
            .map { ListedMachine(status: $0.status) }
        machines.sort { $0.status.name.localizedStandardCompare($1.status.name) == .orderedAscending }
        return LibraryListing(machines: machines, creations: creations)
    }

    // Runs a new creation to its machine; only JobQueue calls it, so that a creation is always a job.
    public func createMachine(_ request: MachineRequest, media: HandedFile? = nil, job: JobID? = nil) async throws
        -> MachineConfiguration
    {
        let creation = try await namingCreations { try await library.beginCreation(request, file: media) }
        return try await run(creation, media: media, job: job)
    }

    private func isWorkedOn(_ id: VirtualMachineID) -> Bool {
        activeCreations[id] != nil || pendingInstalls.contains(id) || claimedResumes[id] != nil
    }

    // The library knows a name is a creation's; whether that creation runs or waits for Resume or Delete is known here.
    private func namingCreations<Result: Sendable>(_ operation: () async throws -> Result) async throws -> Result {
        do {
            return try await operation()
        } catch ServiceError.creationExists(let name, _) {
            let creation = try? await library.creation(named: name)
            throw ServiceError.creationExists(name, interrupted: !(creation.map { isWorkedOn($0.id) } ?? false))
        }
    }

    // Runs a recorded creation again: a download goes on from its partial file, an installation starts over, and a
    // copy that was cut takes the file again.
    public func resumeCreation(named name: String, media: HandedFile? = nil, job: JobID? = nil) async throws
        -> MachineConfiguration
    {
        guard let creation = try await library.creation(named: name) else { throw ServiceError.noSuchMachine(name) }
        guard !isWorkedOn(creation.id) else {
            throw ServiceError.creationExists(creation.name, interrupted: false)
        }
        // Claimed before the first wait, so that a second resume finds it taken.
        claimedResumes[creation.id] = job
        var resumed = creation
        do {
            if creation.needsInstallationFile, media == nil {
                throw ServiceError.installationFileNeeded(creation.installationFile?.name ?? creation.name)
            }
            try await library.checkSpace(for: creation)
            resumed.failure = nil
            try await library.update(resumed)
        } catch {
            claimedResumes[creation.id] = nil
            throw error
        }
        interruptions[creation.id] = nil
        return try await run(resumed, media: media, job: job, resuming: true)
    }

    // The creation's work runs in a task of its own, which a cancelled job and a deleted creation both cancel.
    private func run(_ creation: MachineCreation, media: HandedFile?, job: JobID?, resuming: Bool = false)
        async throws -> MachineConfiguration
    {
        let (steps, reporter) = AsyncStream.makeStream(of: CreationStep.self, bufferingPolicy: .bufferingNewest(16))
        let task = Task {
            try await self.perform(creation, media: media, resuming: resuming) { reporter.yield($0) }
        }
        activeCreations[creation.id] = ActiveCreation(record: creation, step: .preparing, job: job, task: task)
        claimedResumes[creation.id] = nil
        reporters[creation.id] = reporter
        append(.creationStarted, for: creation.id, name: creation.name)
        let following = Task {
            for await step in steps {
                self.setStep(step, of: creation.id)
            }
        }
        defer {
            reporter.finish()
            following.cancel()
            reporters[creation.id] = nil
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    // What the creation a job runs does now, and why its machine is paused, which the job's progress shows.
    public func creationProgress(of job: JobID) -> JobProgress? {
        guard let active = activeCreations.values.first(where: { $0.job == job }) else { return nil }
        return JobProgress(active.step, pauseReason: installationPause(of: active.record.id))
    }

    private func setStep(_ step: CreationStep, of id: VirtualMachineID) {
        activeCreations[id]?.step = step
    }

    private func setRecord(_ record: MachineCreation) {
        activeCreations[record.id]?.record = record
    }

    private func perform(
        _ creation: MachineCreation, media: HandedFile?, resuming: Bool, progress: @escaping ImageProgress
    ) async throws -> MachineConfiguration {
        let id = creation.id
        do {
            let machine = try await make(creation, media: media, resuming: resuming, progress: progress)
            activeCreations[id] = nil
            append(.created, for: id, name: machine.name)
            return machine
        } catch {
            await stopWorker(of: id)
            records[id] = nil
            activeCreations[id] = nil
            if error is CancellationError || Task.isCancelled {
                await library.discardCreation(id)
                thumbnails[id] = nil
                append(.deleted, for: id, name: creation.name)
                throw CancellationError()
            }
            await fail(creation, error)
            throw error
        }
    }

    // The record keeps the failure, so that the creation stays interrupted after osmatesd restarts.
    private func fail(_ creation: MachineCreation, _ error: any Error) async {
        var failed = (try? await library.creations().first { $0.id == creation.id }) ?? creation
        failed.failure = String(describing: error)
        try? await library.update(failed)
        interrupt(creation, .failed(String(describing: error)))
    }

    private func make(
        _ creation: MachineCreation, media: HandedFile?, resuming: Bool, progress: @escaping ImageProgress
    ) async throws -> MachineConfiguration {
        var creation = creation
        let template = try library.template(named: creation.request.image)
        if resuming, creation.phase == .install {
            try await library.restage(creation)
        }
        if let media {
            // The descriptor goes once the file is staged, so that the volume it is on can be ejected.
            defer { try? media.handle.close() }
            if template.source != .cloudImage, !creation.mediaStaged {
                creation = try await library.receiveInstallationFile(media, for: creation, progress: progress)
                setRecord(creation)
            }
        }
        switch template.system {
        case .linux:
            return try await library.finishLinuxCreation(creation, progress: progress)
        case .macOS:
            // A worker installs macOS into the staged bundle and stops.
            let (staged, machine, install) = try await library.stageMacOS(creation, progress: progress)
            setRecord(staged)
            progress(.installingMacOS(fraction: 0))
            try await self.install("macOS", in: machine, with: install, progress: progress)
            return machine
        case .windows:
            // Setup runs in the staged machine and shuts it down at the end, as the answer file has it do.
            let (staged, machine, install) = try await library.stageWindows(creation)
            setRecord(staged)
            progress(.installingWindows)
            try await self.install(
                "Windows", in: machine, with: install, progress: progress,
                afterStart: { try await self.waitForSetup(of: install) },
                failure: { self.setupFailure(of: install) })
            return machine
        }
    }

    // Runs `spec` until its machine stops; the staged bundle then joins the library.
    private func install(
        _ system: String, in machine: MachineConfiguration, with spec: VirtualMachineSpec,
        progress: ImageProgress, afterStart: () async throws -> Void = {}, failure: () -> String? = { nil }
    ) async throws {
        _ = try await start(spec)
        try await afterStart()
        try await waitUntilInstalled(machine.id, system: system, failure: failure)
        records[machine.id] = nil
        progress(.finishing)
        try await library.commitStaged(machine)
    }

    // Throws once the creation is cancelled, when the guest stopped otherwise than by finishing, and once `failure`
    // says why the installation cannot go on.
    private func waitUntilInstalled(
        _ id: VirtualMachineID, system: String, failure: () -> String? = { nil }
    ) async throws {
        var installing = Duration.zero
        var checked = ContinuousClock.now
        while true {
            reapExitedWorkers()
            if let failure = failure() {
                throw ServiceError.launchFailed(failure)
            }
            let status = records[id]?.status
            if let status, status.state.isFinal {
                guard status.state == .stopped else {
                    throw ServiceError.launchFailed(status.detail ?? "\(system) was not installed.")
                }
                return
            }
            let now = ContinuousClock.now
            if status?.state != .paused {
                installing += now - checked
            }
            checked = now
            guard installing < timing.installTimeout else {
                throw ServiceError.launchFailed("\(system) was not installed in time.")
            }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    // The creation's record goes at once, so the worker itself is forced once it outlasts ADR-0049's old bound, as a
    // Windows Setup that waits on its shutdown would (ADR-0060).
    private func stopWorker(of id: VirtualMachineID) async {
        guard let record = records[id], !record.status.state.isFinal,
            let worker = record.status.workerProcessIdentifier
        else { return }
        await launcher.terminate(worker)
        guard let control = record.control else { return }
        Task {
            try? await Task.sleep(for: timing.stopTimeout)
            guard launcher.isRunning(worker) else { return }
            await forcePowerOff(control, worker: worker)
        }
    }

    // An install worker that rejoined a restarted daemon goes on; its machine joins the library when it stops.
    private func adoptInstall(_ creation: MachineCreation) {
        pendingInstalls.remove(creation.id)
        interruptions[creation.id] = nil
        let task = Task { try await self.finishAdoptedInstall(creation) }
        activeCreations[creation.id] = ActiveCreation(record: creation, step: installing(creation), task: task)
    }

    private func finishAdoptedInstall(_ creation: MachineCreation) async throws -> MachineConfiguration {
        let system = creation.request.image == RestoreImage.catalogID ? "macOS" : "Windows"
        do {
            try await waitUntilInstalled(creation.id, system: system)
            records[creation.id] = nil
            setStep(.finishing, of: creation.id)
            let machine = try await library.commitCreation(creation.id)
            activeCreations[creation.id] = nil
            append(.created, for: creation.id, name: machine.name)
            return machine
        } catch {
            await stopWorker(of: creation.id)
            records[creation.id] = nil
            activeCreations[creation.id] = nil
            if error is CancellationError || Task.isCancelled {
                await library.discardCreation(creation.id)
                append(.deleted, for: creation.id, name: creation.name)
                throw CancellationError()
            }
            await fail(creation, error)
            throw error
        }
    }

    // The firmware boots Windows Setup from the answer disc once, and says on its console when it starts it or why it
    // could not; nothing is sent to the machine (ADR-0051).
    private func waitForSetup(of spec: VirtualMachineSpec) async throws {
        let deadline = ContinuousClock.now + timing.setupBootTimeout
        while WindowsInstallation.setupStart(in: library.console(of: spec)) != .started {
            reapExitedWorkers()
            if let failure = setupFailure(of: spec) {
                throw ServiceError.launchFailed(failure)
            }
            guard ContinuousClock.now < deadline, records[spec.id]?.status.state.isFinal == false else {
                throw ServiceError.launchFailed("The firmware did not start Windows Setup.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    // Why the firmware could not start Windows Setup, once its console says so; a loader that fails after it started
    // returns to the firmware, which says that too.
    private func setupFailure(of spec: VirtualMachineSpec) -> String? {
        guard case .failed(let status) = WindowsInstallation.setupStart(in: library.console(of: spec)) else {
            return nil
        }
        return "The firmware could not start Windows Setup\(status.isEmpty ? "" : " (\(status))"). It needs "
            + "Microsoft's ISO image of Windows 11 for Arm."
    }

    public func cloneMachine(_ request: CloneRequest) async throws -> MachineConfiguration {
        let source = try await library.machine(named: request.source)
        try refuseWhileBusy(source.id, name: source.name)
        var owner: MachineOwner?
        if let process = request.ownerProcess {
            guard let found = processes.owner(process) else {
                throw ServiceError.invalidSpecification("Process \(process), the clone's owner, is not running.")
            }
            owner = found
        }
        let clone: MachineConfiguration
        if let name = request.snapshot {
            let snapshot = try await library.snapshot(named: name, of: source)
            clone = try await namingCreations {
                try await library.clone(
                    source, files: library.snapshotFiles(snapshot, of: source), snapshot: snapshot.name,
                    as: request.name, isEphemeral: request.isEphemeral, owner: owner, clipboard: request.clipboard,
                    shares: request.shares)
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
                        owner: owner, clipboard: request.clipboard, shares: request.shares,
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
                    owner: owner, clipboard: request.clipboard, shares: request.shares)
            }
        }
        if let owner {
            watch(owner, of: clone.id)
        }
        countLayout(of: clone)
        append(.created, for: clone.id, name: clone.name)
        return clone
    }

    public func startMachine(named name: String) async throws -> VirtualMachineStatus {
        let machine = try await library.machine(named: name)
        try refuseWhileBusy(machine.id, name: machine.name)
        try await refreshSeed(of: machine)
        return try await start(library.startSpec(for: machine))
    }

    private func refreshSeed(of machine: MachineConfiguration) async throws {
        if isActive(machine.id) {
            throw ServiceError.alreadyRunning(machine.id)
        }
        try await library.refreshSeed(of: machine)
    }

    public func deleteMachine(named name: String) async throws {
        if let creation = try await library.creation(named: name) {
            return try await delete(creation)
        }
        try await remove(library.machine(named: name))
    }

    // A creation stops first: its task ends as cancelled and discards it, or its install worker stops. One that
    // joined the library before the delete reached it is a machine, which goes as the delete asked.
    private func delete(_ creation: MachineCreation) async throws {
        if let task = activeCreations[creation.id]?.task {
            task.cancel()
            if let machine = try? await task.value {
                try await remove(machine)
            }
            return
        }
        if (try? await stopDiscarding(creation.id)) == nil {
            _ = await waitUntilFinal(creation.id, timeout: timing.stopTimeout)
        }
        records[creation.id] = nil
        activeCreations[creation.id] = nil
        interruptions[creation.id] = nil
        pendingInstalls.remove(creation.id)
        thumbnails[creation.id] = nil
        guard await library.discardCreation(creation.id) else {
            if let machine = try await library.machines().first(where: { $0.id == creation.id }) {
                try await remove(machine)
            }
            return
        }
        append(.deleted, for: creation.id, name: creation.name)
    }

    public func createSnapshot(of name: String, named snapshotName: String?, includingMemory: Bool) async throws
        -> SnapshotRecord
    {
        let machine = try await library.machine(named: name)
        try refuseWhileBusy(machine.id, name: machine.name)
        var snapshot = try await library.newSnapshot(named: snapshotName, includingMemory: includingMemory)
        if isActive(machine.id) {
            // The worker takes a person's pause into the snapshot and refuses the host's hold (ADR-0048).
            let control = try runningMachine(machine.id, allowingPaused: true)
            do {
                snapshot.isCrashConsistent = try await !control.snapshot(
                    into: library.stagedSnapshot(snapshot, of: machine), includingMemory: includingMemory)
            } catch {
                await library.discardStagedSnapshot(snapshot, of: machine)
                throw (error as? ServiceError) ?? ServiceError.snapshotFailed(String(describing: error))
            }
        } else {
            guard !includingMemory else {
                throw ServiceError.invalidSpecification("Memory can be saved only while the machine runs.")
            }
            try await library.stageSnapshot(snapshot, of: machine)
        }
        try await library.commitSnapshot(snapshot, of: machine)
        return snapshot
    }

    public func snapshots(of name: String) async throws -> [SnapshotRecord] {
        try await library.snapshots(of: library.machine(named: name))
    }

    public func revert(_ name: String, to snapshotName: String) async throws -> VirtualMachineStatus {
        let machine = try await library.machine(named: name)
        try refuseWhileBusy(machine.id, name: machine.name)
        let snapshot = try await library.snapshot(named: snapshotName, of: machine)
        let wasRunning = try await revertFiles(of: machine, to: snapshot)
        var spec = library.spec(for: machine)
        if snapshot.includesMemory {
            spec.savedState = library.savedState(of: snapshot, of: machine)
            return try await start(spec)
        }
        if wasRunning {
            try await refreshSeed(of: machine)
            return try await start(spec)
        }
        return VirtualMachineStatus(id: machine.id, name: machine.name, state: .stopped, display: machine.display)
    }

    // A compaction that read the old disk would swap it back over the reverted one.
    private func revertFiles(of machine: MachineConfiguration, to snapshot: SnapshotRecord) async throws -> Bool {
        try refuseWhileBusy(machine.id, name: machine.name)
        reverting.insert(machine.id)
        defer { reverting.remove(machine.id) }
        let wasRunning = isActive(machine.id)
        if wasRunning {
            guard try await stopDiscarding(machine.id) else {
                throw ServiceError.controlFailed("\(machine.name) did not stop.")
            }
        }
        try await library.revert(machine, to: snapshot)
        forgetLayout(of: machine.id)
        countLayout(of: machine)
        return wasRunning
    }

    public func deleteSnapshot(_ snapshotName: String, of name: String) async throws {
        let machine = try await library.machine(named: name)
        try await library.deleteSnapshot(library.snapshot(named: snapshotName, of: machine), of: machine)
    }

    // MARK: - Disk images in pieces (ADR-0053)

    // Only while the machine is stopped; nothing else of it waits meanwhile.
    public func compactDisk(named name: String, job: JobID, progress: @escaping @Sendable (Double) -> Void)
        async throws -> DiskCompaction
    {
        let machine = try await library.machine(named: name)
        try refuseWhileBusy(machine.id, name: machine.name)
        if isActive(machine.id) {
            throw ServiceError.compactingRunningMachine(machine.name)
        }
        compacting[machine.id] = job
        append(.compactionStarted(job: job), for: machine.id, name: machine.name)
        defer {
            compacting[machine.id] = nil
            append(.compactionEnded, for: machine.id, name: machine.name)
        }
        let (compaction, layout) = try await library.compactDisk(of: machine, progress: progress)
        forgetLayout(of: machine.id)
        layouts[machine.id] = layout
        return compaction
    }

    // A compaction or a revert counts the disk it leaves, and a delete leaves none.
    private func isBusy(_ id: VirtualMachineID) -> Bool {
        compacting[id] != nil || reverting.contains(id) || deleting.contains(id)
    }

    private func refuseWhileBusy(_ id: VirtualMachineID, name: String) throws {
        if let job = compacting[id] {
            throw ServiceError.diskBeingCompacted(name, job: job)
        }
        if reverting.contains(id) {
            throw ServiceError.machineBeingReverted(name)
        }
        if deleting.contains(id) {
            throw ServiceError.machineBeingDeleted(name)
        }
    }

    // Up to a second of APFS's metadata on a Windows disk, so never on a request's path; a throwaway clone's disk is
    // gone before anyone asks.
    private func countLayout(of machine: MachineConfiguration) {
        guard !machine.isEphemeral, layoutCounts[machine.id] == nil else { return }
        let count = UUID()
        layoutCounts[machine.id] = count
        Task {
            let layout = try? await library.layout(of: machine)
            guard layoutCounts[machine.id] == count else { return }
            layoutCounts[machine.id] = nil
            let before = layouts[machine.id]
            layouts[machine.id] = layout
            // The library asks for the info of a machine an event names.
            if let layout, layout != before {
                append(.diskCounted(extents: layout.extents), for: machine.id, name: machine.name)
            }
        }
    }

    // The disk was reverted, compacted or deleted: what was counted of it, and a count under way, are of the old one.
    private func forgetLayout(of id: VirtualMachineID) {
        layouts[id] = nil
        layoutCounts[id] = nil
    }

    private func countLayoutAfterStop(of id: VirtualMachineID) async {
        guard let machine = try? await library.machines().first(where: { $0.id == id }) else { return }
        countLayout(of: machine)
    }

    private func waitUntilFinal(_ id: VirtualMachineID, timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            reapExitedWorkers()
            if records[id]?.status.state.isFinal ?? true { return true }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return false
    }

    // MARK: - Thumbnails (ADR-0047)

    // A running or paused machine's comes from its worker, at most every `thumbnailReuse`; a stopped one's from its
    // bundle. A paused machine's screen still shows (ADR-0046).
    public func thumbnail(of id: VirtualMachineID) async throws -> MachineThumbnail? {
        reapExitedWorkers()
        if let record = records[id], record.status.state.showsScreen, record.spec.display != nil,
            let control = record.control
        {
            if let kept = thumbnails[id], ContinuousClock.now - kept.taken < timing.thumbnailReuse {
                return kept.thumbnail
            }
            if let taken = try? await takeThumbnail(of: id, with: control, saving: false) {
                return taken
            }
        }
        if let kept = thumbnails[id] {
            return kept.thumbnail
        }
        return await library.thumbnail(of: id)
    }

    private func takeThumbnail(of id: VirtualMachineID, with control: any MachineControl, saving: Bool) async throws
        -> MachineThumbnail
    {
        let screenshot = try await control.screenshot(maxPixelSize: MachineThumbnail.maximumPixelSize)
        let thumbnail = MachineThumbnail(png: screenshot.png, takenAt: .now)
        var kept = Thumbnail(thumbnail: thumbnail, taken: .now, saved: thumbnails[id]?.saved)
        if saving || kept.saved.map({ ContinuousClock.now - $0 >= timing.thumbnailSaving }) ?? true {
            kept.saved = .now
            await library.saveThumbnail(screenshot.png, for: id)
        }
        thumbnails[id] = kept
        return thumbnail
    }

    private func keepFinalThumbnail(of id: VirtualMachineID) async {
        guard let record = records[id], record.status.state.showsScreen, record.spec.display != nil,
            let control = record.control
        else { return }
        // The capture is not joined: a worker that does not answer must not hold up its stop.
        let (ended, end) = AsyncStream.makeStream(of: Void.self)
        Task {
            _ = try? await self.takeThumbnail(of: id, with: control, saving: true)
            end.yield()
        }
        let limit = timing.finalThumbnail
        let timer = Task {
            try? await Task.sleep(for: limit)
            end.yield()
        }
        for await _ in ended { break }
        timer.cancel()
        end.finish()
    }

    // MARK: - Logs and events (ADR-0035)

    public func log(_ source: MachineLogSource, of name: String, limit: Int) async throws -> String {
        guard (1...Self.maximumLog).contains(limit) else {
            throw ServiceError.invalidInput("A log is read in 1 to \(Self.maximumLog) bytes.")
        }
        let configuration = try? await library.machine(named: name)
        let record =
            configuration.flatMap { records[$0.id] }
            ?? records.values.first { $0.status.name == name && !$0.status.state.isFinal }
        guard let id = configuration?.id ?? record?.status.id else { throw ServiceError.noSuchMachine(name) }
        let text: String
        switch source {
        case .console:
            guard let spec = record?.spec ?? configuration.map(library.spec(for:)) else {
                throw ServiceError.noSuchMachine(name)
            }
            text = library.console(of: spec)
        case .worker:
            guard isActive(id), let control = record?.control else {
                throw ServiceError.invalidInput("A worker's log can be read while its machine runs.")
            }
            text = try await control.workerLog()
        case .events:
            text = events.filter { $0.machine == id }
                .map { "\($0.date.formatted(.iso8601))  \($0.kind)" }.joined(separator: "\n")
        }
        let tail = text.utf8.suffix(limit)
        return String(decoding: tail, as: UTF8.self)
    }

    static let maximumLog = 1 << 20

    public func events(after sequence: UInt64?, of machine: VirtualMachineID?, waiting wait: Duration) async throws
        -> [VirtualMachineEvent]
    {
        guard wait >= .zero, wait <= Self.maximumEventWait else {
            throw ServiceError.invalidInput("A wait for events lasts at most \(Self.maximumEventWait).")
        }
        let deadline = ContinuousClock.now + wait
        while true {
            let found = events.filter { event in
                event.sequence > (sequence ?? 0) && (machine == nil || event.machine == machine)
            }
            if !found.isEmpty || ContinuousClock.now >= deadline {
                return found
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    static let maximumEventWait = Duration.seconds(30)
}

extension VirtualMachineSupervisor: WorkerCoordinator {
    public func checkIn(_ id: VirtualMachineID, worker: Int32, control: any MachineControl) async throws
        -> MachineAssignment
    {
        guard let record = records[id] else { throw ServiceError.unknownMachine(id) }
        update(id) { $0.workerProcessIdentifier = worker }
        records[id]?.control = control
        if record.isOrphaned {
            Task { await ownerExited(id) }
        }

        var sharedNetwork: NetworkLease?
        if case .vmnet(let network, .daemon, _) = record.spec.network {
            do {
                sharedNetwork = try await networks.acquire(network)
            } catch {
                throw ServiceError.networkUnavailable(String(describing: error))
            }
            records[id]?.sharedNetwork = sharedNetwork
        }
        return MachineAssignment(
            spec: record.spec, sharedNetwork: sharedNetwork, protectedFolders: library.protectedFolders)
    }

    public func rejoin(
        _ assignment: MachineAssignment,
        state: VirtualMachineState,
        worker: Int32,
        control: any MachineControl
    ) async throws -> MachineAssignment {
        let spec = assignment.spec
        if let record = records[spec.id] {
            // Only the connection was interrupted; this supervisor still owns the machine and its network.
            update(spec.id) { status in
                status.state = state
                status.workerProcessIdentifier = worker
            }
            records[spec.id]?.control = control
            return MachineAssignment(
                spec: record.spec, sharedNetwork: record.sharedNetwork, protectedFolders: library.protectedFolders)
        }

        do {
            try spec.validate()
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        var status = VirtualMachineStatus(id: spec.id, name: spec.name, state: state, display: spec.display)
        status.workerProcessIdentifier = worker
        records[spec.id] = Record(spec: spec, status: status, control: control)
        append(.state(state, detail: nil), for: spec.id, name: spec.name)
        if let creation = try? await library.creations().first(where: { $0.id == spec.id }),
            activeCreations[spec.id] == nil
        {
            adoptInstall(creation)
        }

        // A network ends with the process that created it (ADR-0008), so a restarted supervisor makes a new one.
        if case .vmnet(let network, .daemon, _) = spec.network {
            let lease: NetworkLease
            do {
                lease = try await networks.acquire(network)
            } catch {
                throw ServiceError.networkUnavailable(String(describing: error))
            }
            records[spec.id]?.sharedNetwork = lease
            return MachineAssignment(spec: spec, sharedNetwork: lease, protectedFolders: library.protectedFolders)
        }
        return MachineAssignment(spec: spec, protectedFolders: library.protectedFolders)
    }

    public func report(
        _ state: VirtualMachineState, detail: String?, pauseReason: PauseReason? = nil,
        shutdownWait: ShutdownWait? = nil, for id: VirtualMachineID
    ) async throws {
        guard let record = records[id] else { throw ServiceError.unknownMachine(id) }
        update(id) { status in
            status.state = state
            status.detail = detail
            status.pauseReason = pauseReason
            status.shutdownWait = shutdownWait
        }
        if state == .running, record.spec.provisioning != nil {
            records[id]?.spec.provisioning = nil
            await library.markProvisioned(id)
        }
    }

    // Through the creation's own reporter when its task runs here, so that its steps keep their order.
    public func reportProgress(_ fraction: Double, for id: VirtualMachineID) async throws {
        guard records[id] != nil else { throw ServiceError.unknownMachine(id) }
        guard fraction.isFinite else { throw ServiceError.invalidInput("A fraction of progress is a finite number.") }
        let step = CreationStep.installingMacOS(fraction: min(max(fraction, 0), 1))
        if let reporter = reporters[id] {
            reporter.yield(step)
        } else {
            setStep(step, of: id)
        }
    }

    public func record(_ event: VirtualMachineEvent.Kind, for id: VirtualMachineID) async throws {
        guard let record = records[id] else { throw ServiceError.unknownMachine(id) }
        append(event, for: id, name: record.status.name)
        if case .displayChanged(let display) = event {
            await displayShows(display, on: id)
        }
    }
}

extension VirtualMachineState {
    // A paused machine's guest is held, and its screen still shows (ADR-0046).
    fileprivate var showsScreen: Bool { self == .running || self == .paused }
}
