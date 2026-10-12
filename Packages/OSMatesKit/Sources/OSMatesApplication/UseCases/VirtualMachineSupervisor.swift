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
    }

    public struct Timing: Sendable {
        // How long the firmware has to start installation media, and how far apart the keys for it are pressed.
        public var mediaBootTimeout: Duration
        public var mediaKeyInterval: Duration
        // How long the login screen gets to settle before each key, how still it has to stand, and how long the guest
        // gets to sign in after the password.
        public var signInSettle: Duration
        public var signInQuiet: Duration
        public var signInVerification: Duration
        // How long a restarted daemon waits for workers to rejoin before it deletes ephemeral machines without one.
        public var rejoinGrace: Duration

        public init(
            mediaBootTimeout: Duration = .seconds(60), mediaKeyInterval: Duration = .seconds(1),
            signInSettle: Duration = .seconds(10), signInQuiet: Duration = .milliseconds(300),
            signInVerification: Duration = .seconds(20), rejoinGrace: Duration = .seconds(60)
        ) {
            self.mediaBootTimeout = mediaBootTimeout
            self.mediaKeyInterval = mediaKeyInterval
            self.signInSettle = signInSettle
            self.signInQuiet = signInQuiet
            self.signInVerification = signInVerification
            self.rejoinGrace = rejoinGrace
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

    // Picks up what a previous daemon left: owners to watch, and ephemeral machines whose worker did not rejoin.
    public func resume() async {
        guard let machines = try? await library.machines() else { return }
        for machine in machines {
            if let owner = machine.owner {
                watch(owner, of: machine.id)
            }
        }
        let ephemeral = machines.filter(\.isEphemeral).map(\.id)
        guard !ephemeral.isEmpty else { return }
        Task {
            try? await Task.sleep(for: timing.rejoinGrace)
            for id in ephemeral {
                await removeIfEphemeral(id)
            }
        }
    }

    private func update(_ id: VirtualMachineID, _ change: (inout VirtualMachineStatus) -> Void) {
        guard var record = records[id] else { return }
        let before = record.status
        change(&record.status)
        record.status.updatedAt = .now
        records[id] = record
        let after = record.status
        if after.state != before.state || after.detail != before.detail {
            append(.state(after.state, detail: after.detail), for: id, name: after.name)
        }
        if after.state.isFinal, !before.state.isFinal {
            Task { await removeIfEphemeral(id) }
        }
    }

    private func append(_ kind: VirtualMachineEvent.Kind, for id: VirtualMachineID, name: String) {
        lastSequence += 1
        events.append(VirtualMachineEvent(sequence: lastSequence, machine: id, name: name, kind: kind))
        if events.count > Self.retainedEvents {
            events.removeFirst(events.count - Self.retainedEvents)
        }
    }

    private func runningMachine(_ id: VirtualMachineID) throws -> any MachineControl {
        reapExitedWorkers()
        guard let record = records[id], !record.status.state.isFinal else { throw ServiceError.unknownMachine(id) }
        guard record.status.state == .running, let control = record.control else {
            throw ServiceError.workerNotReady(id)
        }
        return control
    }

    // Waits while the machine starts, as it does right after a start or a revert.
    private func startedMachine(_ id: VirtualMachineID) async throws -> any MachineControl {
        let deadline = ContinuousClock.now + Self.startTimeout
        while records[id]?.status.state == .starting, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            reapExitedWorkers()
        }
        return try runningMachine(id)
    }

    static let startTimeout = Duration.seconds(30)

    private func controllableMachine(_ id: VirtualMachineID) async throws -> any MachineControl {
        let control = try await startedMachine(id)
        guard records[id]?.spec.display != nil else { throw ServiceError.displayUnavailable(id) }
        return control
    }

    private func reapExitedWorkers() {
        for (id, record) in records where !record.status.state.isFinal {
            guard let worker = record.status.workerProcessIdentifier, !launcher.isRunning(worker) else { continue }
            update(id) { status in
                status.state = .failed
                status.detail = "The worker exited without reporting a final state."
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
        update(id) { $0.state = .stopping }
        await launcher.terminate(worker)
    }

    private func removeIfEphemeral(_ id: VirtualMachineID) async {
        guard !isActive(id), let machine = try? await library.machines().first(where: { $0.id == id }),
            machine.isEphemeral
        else { return }
        try? await library.delete(machine)
        records[id] = nil
    }
}

extension VirtualMachineSupervisor: VirtualMachineService {
    public func status() async throws -> ServiceStatus {
        ServiceStatus(
            processIdentifier: identity.processIdentifier,
            startedAt: identity.startedAt,
            version: identity.version,
            sharedNetworks: await networks.networkNames()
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

    public func stop(_ id: VirtualMachineID) async throws {
        reapExitedWorkers()
        guard let record = records[id], !record.status.state.isFinal else { throw ServiceError.unknownMachine(id) }
        guard let worker = record.status.workerProcessIdentifier else { throw ServiceError.workerNotReady(id) }
        update(id) { $0.state = .stopping }
        await launcher.terminate(worker)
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
        }
        if let record, record.status.state == .running, let control = record.control {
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
        guard let id = configuration?.id ?? record?.status.id else { throw ServiceError.noSuchMachine(name) }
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
        }
        if case .share(let share) = change {
            try library.checkShares([share])
        }
        if let record, !record.status.state.isFinal {
            guard record.status.state == .running, let control = record.control else {
                throw ServiceError.workerNotReady(record.status.id)
            }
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
        try await controllableMachine(id).screenshot()
    }

    public func displayState(of id: VirtualMachineID) async throws -> DisplayState {
        try await controllableMachine(id).displayState()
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
        guard spec.boot.engine == .hypervisor else {
            throw ServiceError.displayResizeUnavailable(
                "\(spec.name) runs on Virtualization.framework, whose display keeps the size it starts with until "
                    + "its window resizes it (UI-03).")
        }
        let display = DisplaySpec(width: width, height: height, scale: scale ?? current.scale)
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

    // The worker reports a size the guest shows that the machine's rule takes; the machine keeps it.
    private func displayShows(width: Int, height: Int, on id: VirtualMachineID) async {
        guard let record = records[id], let current = record.spec.display else { return }
        let shown = DisplaySpec(width: width, height: height, scale: current.scale)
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
        return try await startedMachine(id).guest(request)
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

    public func images() async throws -> [GuestImage] {
        library.catalog
    }

    public func createMachine(_ request: MachineRequest) async throws -> MachineConfiguration {
        switch request.image {
        case RestoreImage.catalogID:
            // A worker installs macOS into the staged bundle and stops.
            let (machine, install) = try await library.stageMacOS(request)
            try await self.install("macOS", in: machine, with: install)
            return machine
        case WindowsInstallation.catalogID:
            // Setup runs in the staged machine and shuts it down at the end, as the answer file has it do.
            let (machine, install) = try await library.stageWindows(request)
            try await self.install("Windows", in: machine, with: install) {
                try await self.bootInstallationMedia(of: install)
            }
            return machine
        default:
            return try await library.create(request)
        }
    }

    // Runs `spec` until its machine stops; the staged bundle then joins the library.
    private func install(
        _ system: String, in machine: MachineConfiguration, with spec: VirtualMachineSpec,
        afterStart: () async throws -> Void = {}
    ) async throws {
        do {
            _ = try await start(spec)
            try await afterStart()
            let finished = await waitUntilFinal(machine.id, timeout: Self.installTimeout)
            let status = records[machine.id]?.status
            guard finished, status?.state == .stopped else {
                throw ServiceError.launchFailed(status?.detail ?? "\(system) was not installed in time.")
            }
            records[machine.id] = nil
            try await library.commitStaged(machine)
        } catch {
            if let status = records[machine.id]?.status, !status.state.isFinal,
                let worker = status.workerProcessIdentifier
            {
                await launcher.terminate(worker)
            }
            records[machine.id] = nil
            await library.discardStaged(machine)
            throw error
        }
    }

    static let installTimeout = Duration.seconds(2 * 60 * 60)

    // Microsoft's media boots only when a key is pressed in the five seconds after the firmware starts it. The
    // firmware says on its console when it starts the disc in the DVD-ROM drive.
    private func bootInstallationMedia(of spec: VirtualMachineSpec) async throws {
        let deadline = ContinuousClock.now + timing.mediaBootTimeout
        let startsDisc = { (line: Substring) in line.contains("BdsDxe: starting") && line.contains("DVD-ROM Drive") }
        while !library.console(of: spec).split(whereSeparator: \.isNewline).contains(where: startsDisc) {
            reapExitedWorkers()
            guard ContinuousClock.now < deadline, records[spec.id]?.status.state.isFinal == false else {
                throw ServiceError.launchFailed("The firmware did not start the installation media.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        for _ in 0..<Self.mediaKeyPresses {
            try? await perform([.press(Keystroke(.return))], on: spec.id)
            try await Task.sleep(for: timing.mediaKeyInterval)
        }
    }

    static let mediaKeyPresses = 5

    public func cloneMachine(_ request: CloneRequest) async throws -> MachineConfiguration {
        let source = try await library.machine(named: request.source)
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
            clone = try await library.clone(
                source, files: library.snapshotFiles(snapshot, of: source), snapshot: snapshot.name, as: request.name,
                isEphemeral: request.isEphemeral, owner: owner, clipboard: request.clipboard,
                shares: request.shares)
        } else if isActive(source.id) {
            // A running machine's disks are cloned as for a snapshot: once its agent, if it answers, has written the
            // guest's cached data to them, and while its vCPUs are paused.
            guard records[source.id]?.status.state == .running, let control = records[source.id]?.control else {
                throw ServiceError.workerNotReady(source.id)
            }
            let staged = UUID()
            let files = library.stagedClone(of: source, staged)
            do {
                _ = try await control.snapshot(into: files.url, includingMemory: false)
                clone = try await library.clone(
                    source, files: files, snapshot: nil, as: request.name, isEphemeral: request.isEphemeral,
                    owner: owner, clipboard: request.clipboard, shares: request.shares)
            } catch {
                await library.discardStagedClone(of: source, staged)
                throw error
            }
            await library.discardStagedClone(of: source, staged)
        } else {
            clone = try await library.clone(
                source, files: nil, snapshot: nil, as: request.name, isEphemeral: request.isEphemeral, owner: owner,
                clipboard: request.clipboard, shares: request.shares)
        }
        if let owner {
            watch(owner, of: clone.id)
        }
        return clone
    }

    public func startMachine(named name: String) async throws -> VirtualMachineStatus {
        let machine = try await library.machine(named: name)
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
        let machine = try await library.machine(named: name)
        if isActive(machine.id) {
            throw ServiceError.machineRunning(machine.name)
        }
        try await library.delete(machine)
        records[machine.id] = nil
    }

    public func createSnapshot(of name: String, named snapshotName: String?, includingMemory: Bool) async throws
        -> SnapshotRecord
    {
        let machine = try await library.machine(named: name)
        var snapshot = try await library.newSnapshot(named: snapshotName, includingMemory: includingMemory)
        if isActive(machine.id) {
            guard records[machine.id]?.status.state == .running, let control = records[machine.id]?.control else {
                throw ServiceError.workerNotReady(machine.id)
            }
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
        let snapshot = try await library.snapshot(named: snapshotName, of: machine)
        let wasRunning = isActive(machine.id)
        if wasRunning {
            try await stop(machine.id)
            guard await waitUntilFinal(machine.id, timeout: Self.stopTimeout) else {
                throw ServiceError.controlFailed("\(machine.name) did not stop.")
            }
        }
        try await library.revert(machine, to: snapshot)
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

    public func deleteSnapshot(_ snapshotName: String, of name: String) async throws {
        let machine = try await library.machine(named: name)
        try await library.deleteSnapshot(library.snapshot(named: snapshotName, of: machine), of: machine)
    }

    // The worker's own stop timeout plus a margin.
    static let stopTimeout = Duration.seconds(45)

    private func waitUntilFinal(_ id: VirtualMachineID, timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            reapExitedWorkers()
            if records[id]?.status.state.isFinal ?? true { return true }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return false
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

    public func report(_ state: VirtualMachineState, detail: String?, for id: VirtualMachineID) async throws {
        guard let record = records[id] else { throw ServiceError.unknownMachine(id) }
        update(id) { status in
            status.state = state
            status.detail = detail
        }
        if state == .running, record.spec.provisioning != nil {
            records[id]?.spec.provisioning = nil
            await library.markProvisioned(id)
        }
    }

    public func record(_ event: VirtualMachineEvent.Kind, for id: VirtualMachineID) async throws {
        guard let record = records[id] else { throw ServiceError.unknownMachine(id) }
        append(event, for: id, name: record.status.name)
        if case .displayChanged(let width, let height) = event {
            await displayShows(width: width, height: height, on: id)
        }
    }

    public func requestChange(_ change: MachineSettingChange, for id: VirtualMachineID) async throws {
        _ = try await self.change(change, of: id.description)
    }
}
