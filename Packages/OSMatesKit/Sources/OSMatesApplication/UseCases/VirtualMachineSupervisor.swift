import Foundation
import OSMatesDomain

public actor VirtualMachineSupervisor {
    private struct Record {
        var spec: VirtualMachineSpec
        var status: VirtualMachineStatus
        var sharedNetwork: NetworkLease?
        var control: (any MachineControl)?
    }

    private let networks: any NetworkProvider
    private let launcher: any WorkerLauncher
    private let library: MachineLibrary
    private let identity: (processIdentifier: Int32, version: String, startedAt: Date)
    // How long the firmware has to start installation media, and how far apart the keys for it are pressed.
    private let mediaBoot: (timeout: Duration, keyInterval: Duration)
    private var records: [VirtualMachineID: Record] = [:]

    public init(
        networks: any NetworkProvider,
        launcher: any WorkerLauncher,
        library: MachineLibrary,
        processIdentifier: Int32,
        version: String,
        startedAt: Date = .now,
        mediaBoot: (timeout: Duration, keyInterval: Duration) = (.seconds(60), .seconds(1))
    ) {
        self.networks = networks
        self.launcher = launcher
        self.library = library
        self.mediaBoot = mediaBoot
        identity = (processIdentifier, version, startedAt)
    }

    private func update(_ id: VirtualMachineID, _ change: (inout VirtualMachineStatus) -> Void) {
        guard var record = records[id] else { return }
        change(&record.status)
        record.status.updatedAt = .now
        records[id] = record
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

    private func controllableMachine(_ id: VirtualMachineID) throws -> (DisplaySpec, any MachineControl) {
        let control = try runningMachine(id)
        guard let display = records[id]?.spec.display else { throw ServiceError.displayUnavailable(id) }
        return (display, control)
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
        reapExitedWorkers()
        if let existing = records[spec.id], !existing.status.state.isFinal {
            throw ServiceError.alreadyRunning(spec.id)
        }
        let status = VirtualMachineStatus(id: spec.id, name: spec.name, state: .starting, display: spec.display)
        records[spec.id] = Record(spec: spec, status: status)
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

    public func screenshot(of id: VirtualMachineID) async throws -> Screenshot {
        let (_, control) = try controllableMachine(id)
        return try await control.screenshot()
    }

    public func perform(_ actions: [InputAction], on id: VirtualMachineID) async throws {
        let (display, control) = try controllableMachine(id)
        do {
            for action in actions {
                try action.validate(on: display)
            }
        } catch {
            throw ServiceError.invalidInput(String(describing: error))
        }
        try await control.perform(actions)
    }

    public func run(_ command: GuestCommand, in id: VirtualMachineID) async throws -> GuestCommandResult {
        try validateGuestRequest { try command.validate() }
        return try await startedMachine(id).run(command)
    }

    public func readFile(_ path: String, offset: UInt64, length: Int, in id: VirtualMachineID) async throws
        -> GuestFileChunk
    {
        try validateGuestRequest { try GuestFile.validateRead(path: path, length: length) }
        return try await startedMachine(id).readFile(path, offset: offset, length: length)
    }

    public func writeFile(_ chunk: GuestFileWrite, in id: VirtualMachineID) async throws {
        try validateGuestRequest { try chunk.validate() }
        try await startedMachine(id).writeFile(chunk)
    }

    public func guestInfo(of id: VirtualMachineID) async throws -> GuestInfo {
        try await startedMachine(id).guestInfo()
    }

    private func validateGuestRequest(_ validation: () throws -> Void) throws {
        do {
            try validation()
        } catch {
            throw ServiceError.invalidGuestRequest(String(describing: error))
        }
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
        let deadline = ContinuousClock.now + mediaBoot.timeout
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
            try await Task.sleep(for: mediaBoot.keyInterval)
        }
    }

    static let mediaKeyPresses = 5

    public func startMachine(named name: String) async throws -> VirtualMachineStatus {
        let machine = try await library.machine(named: name)
        try await refreshSeed(of: machine)
        return try await start(library.startSpec(for: machine))
    }

    private func refreshSeed(of machine: MachineConfiguration) async throws {
        reapExitedWorkers()
        if let record = records[machine.id], !record.status.state.isFinal {
            throw ServiceError.alreadyRunning(machine.id)
        }
        try await library.refreshSeed(of: machine)
    }

    public func deleteMachine(named name: String) async throws {
        let machine = try await library.machine(named: name)
        reapExitedWorkers()
        if let record = records[machine.id], !record.status.state.isFinal {
            throw ServiceError.machineRunning(machine.name)
        }
        try await library.delete(machine)
        records[machine.id] = nil
    }

    public func createSnapshot(of name: String, named snapshotName: String?, includingMemory: Bool) async throws
        -> SnapshotRecord
    {
        let machine = try await library.machine(named: name)
        let snapshot = try await library.newSnapshot(named: snapshotName, includingMemory: includingMemory)
        reapExitedWorkers()
        if let record = records[machine.id], !record.status.state.isFinal {
            guard record.status.state == .running, let control = record.control else {
                throw ServiceError.workerNotReady(machine.id)
            }
            do {
                try await control.snapshot(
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
        reapExitedWorkers()
        let wasRunning = records[machine.id].map { !$0.status.state.isFinal } ?? false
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
    static let stopTimeout = Duration.seconds(30)

    private func waitUntilFinal(_ id: VirtualMachineID, timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            reapExitedWorkers()
            if records[id]?.status.state.isFinal ?? true { return true }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return false
    }
}

extension VirtualMachineSupervisor: WorkerCoordinator {
    public func checkIn(_ id: VirtualMachineID, worker: Int32, control: any MachineControl) async throws
        -> MachineAssignment
    {
        guard let record = records[id] else { throw ServiceError.unknownMachine(id) }
        update(id) { $0.workerProcessIdentifier = worker }
        records[id]?.control = control

        var sharedNetwork: NetworkLease?
        if case .vmnet(let network, .daemon, _) = record.spec.network {
            do {
                sharedNetwork = try await networks.acquire(network)
            } catch {
                throw ServiceError.networkUnavailable(String(describing: error))
            }
            records[id]?.sharedNetwork = sharedNetwork
        }
        return MachineAssignment(spec: record.spec, sharedNetwork: sharedNetwork)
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
            return MachineAssignment(spec: record.spec, sharedNetwork: record.sharedNetwork)
        }

        do {
            try spec.validate()
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        var status = VirtualMachineStatus(id: spec.id, name: spec.name, state: state, display: spec.display)
        status.workerProcessIdentifier = worker
        records[spec.id] = Record(spec: spec, status: status, control: control)

        // A network ends with the process that created it (ADR-0008), so a restarted supervisor makes a new one.
        if case .vmnet(let network, .daemon, _) = spec.network {
            let lease: NetworkLease
            do {
                lease = try await networks.acquire(network)
            } catch {
                throw ServiceError.networkUnavailable(String(describing: error))
            }
            records[spec.id]?.sharedNetwork = lease
            return MachineAssignment(spec: spec, sharedNetwork: lease)
        }
        return MachineAssignment(spec: spec)
    }

    public func report(_ state: VirtualMachineState, detail: String?, for id: VirtualMachineID) async throws {
        guard let record = records[id] else { throw ServiceError.unknownMachine(id) }
        update(id) { status in
            status.state = state
            status.detail = detail
        }
        if state == .running, record.spec.provisioning != nil {
            records[id]?.spec.provisioning = nil
            await library.forgetProvisioning(of: id)
        }
    }
}
