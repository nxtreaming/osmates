import Foundation
import OSMatesDomain

// Workers' check-ins, rejoins, reports and events.
extension VirtualMachineSupervisor: WorkerCoordinator {
    // A creation's worker that checks in once its creation began to end quits (ADR-0063).
    public func checkIn(_ id: VirtualMachineID, worker: Int32, control: any MachineControl) async throws
        -> MachineAssignment
    {
        try Self.checkProcess(worker)
        guard let record = records[id], !record.isEnding else { throw ServiceError.unknownMachine(id) }
        let run = record.run
        // A new worker tells whether it can suspend once it knows (ADR-0111).
        update(id) { status in
            status.workerProcessIdentifier = worker
            status.canSuspend = false
        }
        records[id]?.control = control
        if record.isOrphaned {
            Task { await ownerExited(id) }
        }
        // Before the worker ends, so that the machine's state names why (ADR-0078).
        do {
            return try await withControl(leaseNetwork(of: record.spec, in: run))
        } catch let error as NetworkSetupError {
            var problem = await hostNetwork.explain(error.problem)
            problem.systemChange = systemChange()
            let failure = ServiceError.networkUnavailable(machine: await libraryName(of: id), problem)
            failCheckIn(of: id, in: run, failure)
            throw failure
        } catch let failure as ServiceError {
            failCheckIn(of: id, in: run, failure)
            throw failure
        } catch {
            if records[id]?.run == run {
                update(id) { status in
                    status.state = .failed
                    status.detail = String(describing: error)
                }
            }
            throw error
        }
    }

    // A worker of a run that ended meanwhile fails nothing of the next run's (ADR-0148).
    private func failCheckIn(of id: VirtualMachineID, in run: UUID, _ failure: ServiceError) {
        guard records[id]?.run == run else { return }
        update(id) { status in
            status.state = .failed
            status.detail = failure.description
            status.failure = failure.explanation
        }
        records[id]?.startError = failure
    }

    public func rejoin(
        _ assignment: MachineAssignment,
        state: VirtualMachineState,
        worker: Int32,
        control: any MachineControl
    ) async throws -> MachineAssignment {
        try Self.checkProcess(worker)
        let spec = assignment.spec
        // Only the connection was interrupted; this supervisor still owns the machine and its network.
        if let record = records[spec.id], assignment.installation == nil || record.isWorker(worker) {
            guard !record.isEnding else { throw ServiceError.installationEnded("\(spec.name)'s creation ended") }
            // Before the state: a set-up whose report of its last step was lost meanwhile may have stopped since.
            if let step = assignment.installation?.setUpStep, step.isMacOSSetUp,
                record.installation?.setsUpMacOS == true
            {
                records[spec.id]?.installation?.setUpStep = step
            }
            update(spec.id) { status in
                status.state = state
                status.workerProcessIdentifier = worker
            }
            records[spec.id]?.control = control
            takeBuiltSound(spec.frameworkSound, of: spec.id)
            await adoptControl(of: assignment)
            if assignment.installation == nil {
                await settleEgress(of: spec.id)
                await settleDiscs(of: spec.id)
            }
            // A rejoin that found no network to make has none; this one makes it (ADR-0078).
            if record.sharedNetwork == nil, case .vmnet(_, .daemon, _) = record.spec.network {
                return try await withControl(leaseNetworkKeepingTheMachine(of: record.spec, in: record.run))
            }
            return try await withControl(self.assignment(of: spec.id))
        }

        do {
            try spec.validate()
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        var status = VirtualMachineStatus(id: spec.id, name: spec.name, state: state, display: spec.display)
        status.workerProcessIdentifier = worker
        if let installation = assignment.installation {
            let creation = try await liveCreation(installed: spec, by: worker, as: installation)
            records[spec.id] = Record(
                spec: spec, status: status, control: control, lock: assignment.lock, installation: installation,
                stopRequested: state == .stopping)
            append(.state(state, detail: nil), for: spec.id, name: spec.name)
            adoptInstall(creation)
        } else {
            // The run's window choice, which a revert's start and an update's mark keep.
            records[spec.id] = Record(
                spec: spec, status: status, control: control, stoppedAt: state.isFinal ? now : nil,
                lock: assignment.lock, opensWindow: assignment.opensWindow, egressRevision: nil)
            append(.state(state, detail: nil), for: spec.id, name: spec.name)
        }
        guard let run = records[spec.id]?.run else { throw ServiceError.unknownMachine(spec.id) }
        await adoptControl(of: assignment)
        if assignment.installation == nil {
            await rejoinedWithoutItsOwner(assignment)
            await settleEgress(of: spec.id)
            await settleDiscs(of: spec.id)
        }
        // A network ends with the process that created it (ADR-0008), so a restarted supervisor makes a new one; the
        // machine stays when it cannot, and the next rejoin tries again (ADR-0078).
        return try await withControl(leaseNetworkKeepingTheMachine(of: spec, in: run))
    }

    // A change still on its way can overtake the policy in the rejoin's message (ADR-0086 decision 13).
    private func settleEgress(of id: VirtualMachineID) async {
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        records[id]?.egressRevision = nil
        try? await settleUnknownEgress(of: id)
    }

    func settleUnknownEgress(of id: VirtualMachineID) async throws {
        guard let record = records[id], record.egressRevision == nil,
            record.status.state == .running || record.status.state == .paused, let control = record.control
        else { return }
        let settled = try await answered(by: id, call: "the network access", within: timing.quickAnswer) {
            try await control.settleEgress()
        }
        records[id]?.egressRevision = settled.revision
        records[id]?.spec.egress = settled.policy == .open ? nil : settled.policy
        guard let machine = await library.machine(id: id), machine.egressPolicy != settled.policy else { return }
        try await library.record(.egress(.replace(settled.policy)), for: machine)
    }

    // A run's clone the person held when its osmatesd ended is kept for them, as its run ended then (ADR-0085 point
    // 15), while their hold outlives the restart: only then does the worker hear it is kept. An owner that ended before
    // the worker rejoined is acted on once, now (ADR-0124 point 9).
    private func rejoinedWithoutItsOwner(_ assignment: MachineAssignment) async {
        let id = assignment.spec.id
        if assignment.control?.isPaused == true, await library.machine(id: id)?.ownedByRun == true,
            personsHold(on: id) != nil
        {
            keptForThePerson.insert(id)
        }
        if ownerGone.remove(id) != nil {
            Task { await ownerExited(id) }
        }
    }

    private static func checkProcess(_ worker: Int32) throws {
        guard worker > 0 else {
            throw ServiceError.invalidInput("\(worker) is not the process identifier of a worker.")
        }
    }

    // Every assignment osmatesd returns comes from its record, so that none drops the installation.
    private func assignment(of id: VirtualMachineID) throws -> MachineAssignment {
        guard let record = records[id] else { throw ServiceError.unknownMachine(id) }
        return MachineAssignment(
            spec: record.spec, lock: record.lock, sharedNetwork: record.sharedNetwork,
            protectedFolders: library.protectedFolders, installation: record.installation,
            opensWindow: record.opensWindow, ownDiscs: library.ownDiscs(of: id),
            copiedDisc: library.copiedDisc(in: record.spec), discClones: library.discClones(of: id, lock: record.lock),
            startsFromDisc: record.startsFromDisc, macOS: library.host.macOS)
    }

    // Throws NetworkSetupError when the network does not start (ADR-0078). A lease gives back the one it replaces, and
    // goes back itself once its run ended or another run took the record meanwhile, which it leaves alone (ADR-0148).
    func leaseNetwork(of spec: VirtualMachineSpec, in run: UUID) async throws -> MachineAssignment {
        guard case .vmnet(let named, .daemon, _) = spec.network else { return try assignment(of: spec.id) }
        let lease: NetworkLease
        do {
            lease = try await networks.acquire(try await recordedSpec(of: named))
        } catch let error as NetworkSetupError {
            throw error
        } catch let error as ServiceError {
            throw error
        } catch let taken as NetworkNameTaken {
            throw ServiceError.networkNameTaken(taken.running, machines: [])
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        guard let record = records[spec.id], record.run == run else {
            await networks.release(lease)
            throw ServiceError.unknownMachine(spec.id)
        }
        let givenBack: NetworkLease?
        if record.status.state.isFinal {
            givenBack = lease
        } else {
            records[spec.id]?.sharedNetwork = lease
            givenBack = record.sharedNetwork == lease ? nil : record.sharedNetwork
        }
        let assignment = try assignment(of: spec.id)
        if let givenBack {
            await networks.release(givenBack)
        }
        return assignment
    }

    // MARK: - Fixed addresses (ADR-0148 point 8, amended)

    func loadNetworkRecords() throws -> NetworkRecords {
        guard let networkRecords else { return NetworkRecords() }
        do {
            return try networkRecords.load()
        } catch {
            throw ServiceError.storageFailed(String(describing: error))
        }
    }

    private func saveNetworkRecords(_ records: NetworkRecords) throws {
        do {
            try networkRecords?.save(records)
        } catch {
            throw ServiceError.storageFailed(String(describing: error))
        }
    }

    // A network that runs keeps the reservations vmnet made it with, so its record changes only once it is made again:
    // a new or changed address on it is refused, and one that goes waits.
    func recordFixedAddress(
        _ address: IPv4Address?, of configuration: MachineConfiguration, on choice: NetworkChoice,
        library machines: [MachineConfiguration], running: [NetworkSpec]
    ) throws {
        guard networkRecords != nil else {
            if address != nil {
                throw ServiceError.invalidInput("This osmatesd keeps no records of networks, so it fixes no address.")
            }
            return
        }
        guard let macAddress = configuration.network?.macAddress else {
            if address != nil { throw ServiceError.invalidInput("\(configuration.name) has no network device.") }
            return
        }
        let stored = try loadNetworkRecords()
        var next: NetworkRecords
        do {
            next = try stored.assigning(
                address, to: configuration.id, macAddress: macAddress, on: choice.network, library: machines)
        } catch {
            throw ServiceError.fixedAddressRefused(error)
        }
        let runs = next.changed(from: stored).intersection(activeNetworks(made: running))
        if address != nil, let target = choice.network?.name, runs.contains(target) {
            let holders = records.values
                .filter { !$0.status.state.isFinal && Self.daemonNetworkName($0.spec) == target }
                .map(\.status.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            throw ServiceError.fixedAddressRefused(.networkRuns(network: target, machines: holders))
        }
        // A subnet the Mac reaches already would hide that part from it once the network is made.
        if address != nil, let target = choice.network?.name, let subnet = next.record(named: target)?.subnet,
            let interface = hostNetwork.interface(routing: subnet)
        {
            throw ServiceError.fixedAddressRefused(.subnetRouted(subnet, interface: interface))
        }
        next = next.keeping(runs, from: stored)
        if next != stored {
            try saveNetworkRecords(next)
        }
    }

    // Changes only while the network doesn't run, as vmnet takes the interface only as it makes a network (ADR-0078).
    func recordNetworkInterface(
        _ interface: NetworkInterfaceChoice, of network: NetworkSpec, running: [NetworkSpec], saving: Bool = true
    ) throws {
        guard networkRecords != nil else {
            throw ServiceError.invalidInput("This osmatesd keeps no records of networks, so it sets no interface.")
        }
        let stored = try loadNetworkRecords()
        let next: NetworkRecords
        do {
            next = try stored.sending(network, through: interface.name)
        } catch {
            throw ServiceError.settingOutOfRange(error.description)
        }
        guard next != stored else { return }
        if activeNetworks(made: running).contains(network.name) {
            let holders = records.values
                .filter { !$0.status.state.isFinal && Self.daemonNetworkName($0.spec) == network.name }
                .map(\.status.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            throw ServiceError.fixedAddressRefused(.networkRuns(network: network.name, machines: holders))
        }
        if saving {
            try saveNetworkRecords(next)
        }
    }

    // The networks that run or are being made: a start's record names its network before vmnet lists it.
    private func activeNetworks(made: [NetworkSpec]) -> Set<String> {
        Set(made.map(\.name)).union(
            records.values.filter { !$0.status.state.isFinal }.compactMap { Self.daemonNetworkName($0.spec) })
    }

    private static func daemonNetworkName(_ spec: VirtualMachineSpec) -> String? {
        if case .vmnet(let network, .daemon, _)? = spec.network { network.name } else { nil }
    }

    // The spec osmatesd makes a library machine's network from: its record's while it runs, else the record without
    // the addresses of machines that left it, which the record then drops. Other networks that run or are being made
    // keep their records as they are.
    private func recordedSpec(of network: NetworkSpec) async throws -> NetworkSpec {
        guard network.isPlain, networkRecords != nil else { return network }
        await waitForTurn(.networkRecords)
        defer { endTurn(.networkRecords) }
        let stored = try loadNetworkRecords()
        guard stored.record(named: network.name) != nil else { return network }
        let made = await networks.networks()
        if made.contains(where: { $0.name == network.name }) {
            return stored.spec(for: network)
        }
        let others = activeNetworks(made: made).subtracting([network.name])
        let kept = stored.kept(by: try await library.machines()).keeping(others, from: stored)
        if kept != stored {
            try saveNetworkRecords(kept)
        }
        return kept.spec(for: network)
    }

    private func leaseNetworkKeepingTheMachine(of spec: VirtualMachineSpec, in run: UUID) async throws
        -> MachineAssignment
    {
        do {
            return try await leaseNetwork(of: spec, in: run)
        } catch let error as NetworkSetupError {
            var problem = await hostNetwork.explain(error.problem)
            problem.systemChange = systemChange()
            guard records[spec.id]?.run == run else { throw ServiceError.unknownMachine(spec.id) }
            var assignment = try assignment(of: spec.id)
            assignment.networkProblem = problem
            return assignment
        }
    }

    // Checked again after the wait for the record, so that a delete, a resume or another worker meanwhile wins.
    private func liveCreation(
        installed spec: VirtualMachineSpec, by worker: Int32, as installation: MachineAssignment.Installation
    ) async throws -> MachineCreation {
        try refuseTakingBack(spec)
        let creation = try await library.creations().first { $0.id == spec.id }
        let holder = await library.installWorker(of: spec.id)
        try refuseTakingBack(spec)
        guard let creation, creation.phase == (installation.setsUpMacOS ? .setUp : .install) else {
            throw ServiceError.installationEnded("\(spec.name)'s creation ended")
        }
        if let failure = creation.failure {
            // The refusal's text ends the sentence with its own period.
            let problem = failure.problem.description
            let reason = problem.hasSuffix(".") ? String(problem.dropLast()) : problem
            throw ServiceError.installationEnded("\(creation.name)'s creation failed: \(reason)")
        }
        if let holder, holder != worker {
            throw ServiceError.installationEnded("another worker installs \(creation.name)")
        }
        return creation
    }

    private func refuseTakingBack(_ spec: VirtualMachineSpec) throws {
        let (id, name) = (spec.id, spec.name)
        if deleting.contains(id) {
            throw ServiceError.installationEnded("\(name)'s creation is being deleted")
        }
        if endingInstalls.contains(id) {
            throw ServiceError.installationEnded("\(name)'s creation ended")
        }
        if claimedResumes[id] != nil {
            throw ServiceError.installationEnded("a resume installs \(name) again")
        }
        if activeCreations[id] != nil || records[id] != nil {
            throw ServiceError.installationEnded("another worker installs \(name)")
        }
    }

    // A worker that is not the machine's, as one that ended a start a later start replaced, is not heard (ADR-0078).
    public func report(_ report: WorkerReport, for id: VirtualMachineID) async throws {
        guard let record = records[id] else { throw ServiceError.unknownMachine(id) }
        guard record.isWorker(report.worker) else { return }
        if report.endsWorker {
            records[id]?.endingWorker = report.worker
        }
        takeBuiltSound(report.frameworkSound, of: id)
        var failure: ServiceError?
        if report.state == .failed, let cause = report.startFailure {
            if cause == .machineLimit, waitsAgain(id, after: record) {
                return
            }
            failure = await words(cause, of: record)
        }
        if report.state == .suspended, let restoreFailure = report.restoreFailure,
            record.spec.savedState == .suspension,
            record.afterUpdate?.action != .resume
        {
            failure = await notRestored(record, because: restoreFailure)
        }
        // The start from the disk that follows keeps the run's place (ADR-0104).
        var bootsFromDisk = false
        if report.state == .stopped, report.restoreFailure != nil, case .snapshot = record.spec.savedState {
            bootsFromDisk = true
        }
        let discardsUpdatesMemory =
            report.state == .suspended && report.restoreFailure != nil && record.spec.savedState == .suspension
            && record.afterUpdate?.action == .resume
        if bootsFromDisk || discardsUpdatesMemory {
            keptPlaces.insert(id)
        }
        var (state, detail) = (report.state, report.detail)
        let notes = [record.savedFirst, record.startNote].compactMap(\.self)
        if report.state == .running, !notes.isEmpty {
            detail = (notes + [detail].compactMap(\.self)).joined(separator: " ")
            records[id]?.startNote = nil
            records[id]?.savedFirst = nil
        }
        // A sandbox's stop resumes the person's pause for its diff, and the machine stays stopping (ADR-0082).
        if report.state == .running, takingDiffs[id] != nil {
            (state, detail) = (.stopping, Self.takingTheDiff)
        }
        if let failure {
            records[id]?.startError = failure
        }
        update(id) { status in
            status.state = state
            status.detail = failure?.description ?? detail
            status.pauseReason = report.pauseReason
            status.shutdownWait = report.shutdownWait
            status.suspension = report.state == .suspended ? report.suspension : nil
            if let failure {
                status.failure = failure.explanation
            }
        }
        if bootsFromDisk, let failure = report.restoreFailure {
            Task {
                // Before the start, so that the guest hears its memory did not load (ADR-0131).
                await noteGuestRevertBooted(of: id, because: failure)
                await bootFromDisk(id, because: failure)
            }
        }
        // Memory saved for an update is discarded if it cannot be restored (ADR-0093 point 10).
        if discardsUpdatesMemory, let failure = report.restoreFailure, let marked = record.afterUpdate {
            discardingUpdatesMemory.insert(id)
            Task { await discardUpdatesMemory(id, saved: marked, because: failure) }
        }
    }

    // The source the worker could build beside osmatesd's choice, which a memory snapshot of the run keeps (ADR-0144
    // point 8).
    private func takeBuiltSound(_ built: FrameworkSound?, of id: VirtualMachineID) {
        guard let source = built?.source else { return }
        records[id]?.spec.frameworkSound?.source = source
    }

    private func discardUpdatesMemory(_ id: VirtualMachineID, saved marked: AfterUpdate, because failure: String) async
    {
        defer {
            discardingUpdatesMemory.remove(id)
            releasePlace(of: id)
        }
        guard let record = records[id], record.status.state == .suspended,
            let machine = try? await library.machines().first(where: { $0.id == id })
        else { return }
        do {
            try await library.discardSuspension(of: machine)
        } catch {
            return update(id) { status in
                status.detail = "\(failure) Its memory cannot be discarded: \(error)"
            }
        }
        noteSuspensionDiscarded(id, name: machine.name)
        let reason = failure.hasSuffix(".") ? failure : failure + "."
        await bootFromDisk(
            id,
            because: "Its memory, saved by OSMates \(marked.version) for the update, does not load in OSMates "
                + "\(build?.version ?? identity.version): \(reason)",
            withoutNetwork: marked.startOptions.withoutNetwork)
    }

    // Saved memory the machine did not take left it stopped: it starts from the reverted disk with its configuration,
    // network included, which a restore's spec may leave out (ADR-0078, ADR-0079); memory the update saved leaves out
    // the network its run left out, as the update's mark says (ADR-0093 point 10). The snapshot its start took first is
    // still to be told (ADR-0094).
    private func bootFromDisk(_ id: VirtualMachineID, because failure: String, withoutNetwork: Bool = false) async {
        defer { releasePlace(of: id) }
        guard let record = records[id], record.status.state == .stopped else { return }
        var spec = record.spec
        spec.savedState = nil
        let note = "\(failure) The machine started from its disk instead."
        do {
            if let machine = try await library.machines().first(where: { $0.id == id }) {
                _ = try await coldStart(
                    machine, options: StartOptions(opensWindow: record.opensWindow, withoutNetwork: withoutNetwork),
                    startNote: note, savedFirst: record.savedFirst)
                return
            }
            _ = try await launch(
                spec, installation: nil, opensWindow: record.opensWindow, startNote: note,
                savedFirst: record.savedFirst)
        } catch {
            update(id) { status in
                status.state = .failed
                status.detail =
                    "\(failure) Starting it from its disk failed too: "
                    + ((error as? ServiceError)?.description ?? String(describing: error))
            }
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

    // A step from another worker, or after the machine's end, counts for nothing (ADR-0078, ADR-0080).
    public func reportStep(_ step: CreationStep, worker: Int32, for id: VirtualMachineID) async throws {
        guard let record = records[id] else { throw ServiceError.unknownMachine(id) }
        guard record.installation?.setsUpMacOS == true, step.isMacOSSetUp else {
            throw ServiceError.invalidInput("Only a macOS creation's set-up reports \(step).")
        }
        guard record.isWorker(worker), !record.status.state.isFinal, !record.isEnding else { return }
        records[id]?.installation?.setUpStep = step
        if let reporter = reporters[id] {
            reporter.yield(step)
        } else {
            setStep(step, of: id)
        }
    }

    // Taken only from the set-up's own worker while it runs, into the staged machine (ADR-0125).
    public func reportSetUp(_ notSet: MacOSLocale.NotSet, worker: Int32, for id: VirtualMachineID) async throws {
        guard let record = records[id] else { throw ServiceError.unknownMachine(id) }
        guard record.installation?.setsUpMacOS == true else {
            throw ServiceError.invalidInput("Only a macOS creation's set-up reports what its guest did not set.")
        }
        guard record.isWorker(worker), !record.status.state.isFinal, !record.isEnding else { return }
        try await library.recordSetUp(notSet, of: id)
    }

    // A growth's outcome says whether a later start tries again, which only the machine's record knows (ADR-0088). A
    // driver pass's end is recorded in the same turn, for the run's pass only (ADR-0114).
    public func record(_ event: VirtualMachineEvent.Kind, for id: VirtualMachineID) async throws {
        guard let record = records[id] else { throw ServiceError.unknownMachine(id) }
        if case .credential = event {
            throw ServiceError.invalidInput("A credential's events are osmatesd's own.")
        }
        if case .windowsDriversInstalled(let report) = event, let pass = record.spec.windowsDriverPass,
            pass.set == report.set, pass.snapshot == report.snapshot
        {
            let turn = Turn(machine: id, kind: .settings)
            await waitForTurn(turn)
            try? await library.recordWindowsDrivers(WindowsDriverRecord(report), of: id)
            endTurn(turn)
        }
        // Only a change osmatesd recorded is one: a spec file's machine starts again from its file.
        if case .gpuPages(let fourKiB) = event {
            let turn = Turn(machine: id, kind: .settings)
            await waitForTurn(turn)
            let recorded = (try? await library.recordFourKiBPages(fourKiB, of: id)) ?? false
            endTurn(turn)
            guard recorded else { return }
        }
        switch event {
        case .displayFellBack: records[id]?.displayFellBack = true
        case .displayRecovered: records[id]?.displayFellBack = false
        case .restarted:
            records[id]?.displayFellBack = false
            records[id]?.screenWaitsForRestart = false
            // Its agent answers again before the runner hears the login screen.
            records[id]?.signedIn = nil
        case .signedIn(let user): records[id]?.signedIn = user
        case .loginScreen: records[id]?.signedIn = nil
        default: break
        }
        settleDiscs(after: event, of: id)
        if let outcome = PartitionGrowthOutcome(event), let expected = record.spec.partitionGrowth {
            // config.json is read and written whole, as a setting change does in its turn.
            let turn = Turn(machine: id, kind: .settings)
            await waitForTurn(turn)
            let retries = (try? await library.recordPartitionGrowth(outcome, of: id, expected: expected)) ?? false
            endTurn(turn)
            append(outcome.event(retrying: retries), for: id, name: record.status.name)
            return
        }
        append(event, for: id, name: record.status.name)
        // The macOS on which a guest's network last connected, which a network that no longer starts names (ADR-0104).
        if case .networkChanged(.connected) = event, let systems {
            systems.recordNetworked(systems.current())
        }
        if case .agentConnected = event {
            agentWaitsEnded.remove(id)
            installedSystemAnswered(id)
            readsTheFirstLogon(of: id)
            await recordFirstAnswer(of: id)
            await recordAnswerInRun(of: id)
            await nameGuest(of: id)
            await keepScreenOn(of: id)
            // The runner says signedIn only when the account changes, not when its agent connects again.
            if let user = records[id]?.signedIn {
                await keepScreenOn(of: id, account: user)
            }
        }
        if case .signedIn(let user) = event {
            await fillAccount(of: id, with: user)
            await keepScreenOn(of: id, account: user)
        }
        if case .personTookControl = event {
            await pauseControl(of: id)
        }
        if case .keptCloneUnseen = event, keptForThePerson.remove(id) != nil {
            try? await discardClone(id, workspace: .take)
        }
        if case .displayChanged(let display) = event {
            await displayShows(display, on: id)
        }
        if case .suspendable(let can) = event, records[id]?.status.state.isFinal == false {
            records[id]?.status.canSuspend = can
        }
        switch event {
        case .rosettaRegistered(let byGuest): records[id]?.rosettaGuest = .registered(byGuest: byGuest)
        case .rosettaNotRegistered(let reason): records[id]?.rosettaGuest = .failed(reason: reason)
        default: break
        }
    }
}

extension VirtualMachineSupervisor {
    // The worker's drives are the run's: after any disc event osmatesd takes them in a settings turn, so that an event
    // that comes late never undoes a change made since, and records drive 1's disc in config.json. Without the worker's
    // answer, a guest's eject or a disc that did not open still clears the disc osmatesd knew of when it came, if that
    // is still the drive's. A creation's worker keeps its own discs (ADR-0152).
    private func settleDiscs(after event: VirtualMachineEvent.Kind, of id: VirtualMachineID) {
        let gone: Int
        switch event {
        case .discEjected(let drive, _, .guest), .discUnavailable(let drive, _, _): gone = drive
        case .discInserted, .discEjected: gone = 0
        default: return
        }
        let drives = records[id]?.spec.discDrives ?? []
        let left = DiscChange.eject(drive: gone, force: false).index(among: drives).map { ($0, drives[$0].disc) }
        Task { await settleDiscs(of: id, left: left) }
    }

    func settleDiscs(of id: VirtualMachineID, left: (index: Int, disc: URL?)? = nil) async {
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        guard let record = records[id], record.installation == nil, var drives = record.spec.discDrives else { return }
        let worker = record.status.workerProcessIdentifier
        if let answer = await workersDiscDrives(record), answer.count == drives.count {
            drives = zip(drives, answer).map { DiscDrive(disc: $1.disc, isRequired: $0.isRequired) }
        } else if let left, drives.indices.contains(left.index), drives[left.index].disc == left.disc {
            drives[left.index].disc = nil
        } else {
            return
        }
        guard records[id]?.status.workerProcessIdentifier == worker else { return }
        records[id]?.spec.discDrives = drives
        guard let configuration = await library.machine(id: id), configuration.disc != drives.first?.disc else {
            return
        }
        let change =
            drives.first?.disc.map { DiscChange.insert($0, drive: 1, force: false) } ?? .eject(drive: 1, force: false)
        guard (try? await library.record(.disc(change), for: configuration)) != nil else { return }
        // The disc event came before this turn, so the library's Disc row reads config.json again on this one.
        append(.settingsChanged, for: id, name: configuration.name)
    }

    private func workersDiscDrives(_ record: Record) async -> [DiscDrive]? {
        guard let control = record.control, !record.status.state.isFinal else { return nil }
        return try? await answered(by: record.status.id, call: "the disc drives", within: timing.quickAnswer) {
            try await control.discDrives()
        }
    }
}
