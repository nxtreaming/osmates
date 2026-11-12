import Foundation
import OSMatesDomain

// A run's network path and what its policy did to it (ADR-0086).
struct RunnerEgress {
    // Nil for a run without its network device.
    var run: EgressRunState?
    var path: EgressPath?
    var restartNeeded = false
    var revision = 0
    var activity = EgressActivity()
    var records: Task<Void, Never>?
    var isChanging = false
    var waiters: [CheckedContinuation<Void, Never>] = []
}

extension VirtualMachineRunner {
    var egressPolicy: EgressPolicy {
        assignment?.spec.egressPolicy ?? .open
    }

    // The path a run takes as it begins: from its disk by its policy, or the one its saved memory was saved on, under
    // the policy now (ADR-0086 decisions 1 and 3). An engine run is always filtered.
    static func plannedPath(of spec: VirtualMachineSpec, saved: SavedNetworkPath?) -> (
        path: EgressPath, resume: SavedResume?
    ) {
        guard spec.boot.engine == .virtualization else { return (.filtered, nil) }
        guard let saved else { return (spec.egressPathAtStart, nil) }
        let resume = saved.resume(under: spec.egressPolicy)
        return (resume.path, resume)
    }

    // The path the memory a Virtualization.framework run resumes from was saved on: a suspension's record says, for a
    // spec file's as for the library's; a snapshot's osmatesd puts in the spec from the snapshot's record. Nil for a
    // start from the disk or on the engine; memory whose path is not known is not restored.
    func savedNetworkPath(resuming spec: VirtualMachineSpec) throws(MachineRestoreFailure) -> SavedNetworkPath? {
        guard spec.boot.engine == .virtualization else { return nil }
        switch spec.savedState {
        case nil:
            return nil
        case .snapshot:
            guard let path = spec.savedNetworkPath else {
                throw .notRestored("the spec does not say which network path the snapshot's memory was saved on")
            }
            return path
        case .suspension:
            guard let folder = spec.suspension, let suspensions else {
                throw .notRestored("the spec has no suspension to resume")
            }
            let record: Suspension?
            do {
                record = try suspensions.suspension(at: SuspensionFiles(url: folder))
            } catch {
                throw .notRestored("its suspension's record could not be read: \(error)")
            }
            guard let record else { throw .notRestored("the machine has no suspension to resume") }
            return record.networkPath
        }
    }

    // The filter takes the spec's policy before the machine is made, and its records feed the log, the window's
    // activity and the events from then on.
    func beginEgress(_ spec: VirtualMachineSpec, path: EgressPath, resume: SavedResume?) {
        egress?.apply(spec.egressPolicy)
        guard spec.network != nil else { return }
        egressState.path = path
        egressState.run = resume?.state ?? (path == .filtered ? .filtered : .direct)
        egressState.restartNeeded = resume?.restartNeeded ?? false
        if let egress, egressState.records == nil {
            egressState.records = Task { [weak self] in
                for await batch in egress.records {
                    await self?.take(batch)
                }
            }
        }
        if path == .filtered {
            followCredentialGateways()
        }
        writeEgressLog([.policy(spec.egressPolicy, path: egressState.run, machine: id)])
        publishEgress()
    }

    // The filter stops with the run, whose last records reach the log, the window and the events before the run ends;
    // a stopped window keeps none of it (ADR-0048).
    func endEgress() async {
        endCredentialRoutes()
        egress?.stop()
        await egressState.records?.value
        egressState.records = nil
    }

    func take(_ batch: [EgressRecord]) async {
        let logsTraffic = egressState.run == .filtered && egressPolicy.isFiltering
        let (events, logged) = egressState.activity.take(batch, at: .now, logsTraffic: logsTraffic)
        // The filter's own policy records leave the log to the runner's, which name the run's path.
        writeEgressLog(logged.filter { $0.type != .policy })
        for block in events {
            await record(.egressBlocked(block))
        }
        if !events.isEmpty {
            publishEgress()
        }
    }

    func writeEgressLog(_ records: [EgressRecord]) {
        guard !records.isEmpty, let log = egressLog, let file = assignment?.spec.egressLog else { return }
        do {
            try log.append(records, to: file)
        } catch {
            self.log("The egress log could not be written: \(error)")
        }
    }

    public func applyEgress(_ policy: EgressPolicy, over revision: Int) async throws -> EgressApplied {
        try await applyEgress(policy, ifAt: revision)
    }

    // A settling waits for a change still attaching, so the policy it names is the one the run has.
    public func settleEgress() async throws -> AppliedEgress {
        try await withEgressTurn {
            guard assignment != nil else { throw ServiceError.workerNotReady(id) }
            egressState.revision += 1
            return AppliedEgress(policy: egressPolicy, revision: egressState.revision)
        }
    }

    func applyEgress(_ policy: EgressPolicy, ifAt revision: Int? = nil) async throws -> EgressApplied {
        try await withEgressTurn { try await changeEgress(to: policy, ifAt: revision) }
    }

    func applyEgress(_ edit: EgressEdit) async throws -> EgressApplied {
        try await withEgressTurn { try await changeEgress(to: edit.applied(to: egressPolicy), ifAt: nil) }
    }

    // One change or settling at a time, from the revision's check through the attachment (ADR-0086 decision 13).
    func withEgressTurn<Result: Sendable>(_ body: () async throws -> Result) async rethrows -> Result {
        if egressState.isChanging {
            await withCheckedContinuation { egressState.waiters.append($0) }
        } else {
            egressState.isChanging = true
        }
        defer {
            if egressState.waiters.isEmpty {
                egressState.isChanging = false
            } else {
                egressState.waiters.removeFirst().resume()
            }
        }
        return try await body()
    }

    // A policy for the running machine, as its path takes it (ADR-0086 decision 4): in the filter on a filtered run; on a direct
    // run, the attachment off for blocked and allowlist and back on for open.
    private func changeEgress(to policy: EgressPolicy, ifAt revision: Int?) async throws -> EgressApplied {
        guard assignment != nil else { throw ServiceError.workerNotReady(id) }
        if let revision, revision != egressState.revision {
            throw ServiceError.egressChangedMeanwhile
        }
        egressState.revision += 1
        recordEgress(policy)
        guard let run = egressState.run, let machine else {
            egress?.apply(policy)
            writeEgressLog([.policy(policy, path: nil, machine: id)])
            publishEgress()
            await enforceUSBPolicy()
            return .live
        }
        let change = run.after(policy)
        switch change.link {
        case .applyInFilter:
            egress?.apply(policy)
        case .detach:
            egress?.apply(policy)
            await machine.detachNetwork()
            log("The machine's network was taken off for its network access, \(policy.mode.rawValue).")
        case .attach:
            egress?.apply(policy)
            await machine.attachNetwork()
            linkChanges()
            log("The machine's network is back on: its network access is open.")
        case .none:
            egress?.apply(policy)
        }
        egressState.run = change.state
        egressState.restartNeeded = change.applied.restartNeeded
        writeEgressLog([.policy(policy, path: change.state, machine: id)])
        publishEgress()
        await enforceUSBPolicy()
        await refreshRestrictedNetwork()
        if change.link == .attach {
            startReadinessCheck()
        }
        return change.applied
    }

    public func egressStatus() -> EgressStatus {
        let counts = egressState.run == .filtered ? egress?.status() : nil
        return EgressStatus(
            policy: egressPolicy, path: egressState.path, run: egressState.run,
            restartNeeded: egressState.restartNeeded,
            pathFollowsPolicy: assignment?.spec.boot.engine == .virtualization, allowed: counts?.allowed ?? 0,
            refused: counts?.refused ?? 0, lastRefusal: egressState.activity.lastRefusal,
            sharedNetwork: sharedNetworkName)
    }

    private var sharedNetworkName: String? {
        guard case .vmnet(let network, .daemon, _) = assignment?.spec.network else { return nil }
        return network.name
    }

    // What the window's Network Activity shows, oldest first.
    public func egressActivity() -> [EgressRecord] {
        egressState.activity.recent
    }

    func publishEgress() {
        let status = egressStatus()
        publish { $0.egress = status }
    }

    // A detached run's readiness says so at once; a filtered one in allowlist or blocked is restricted (ADR-0086 decision 14).
    func refreshRestrictedNetwork() async {
        guard assignment?.spec.network != nil else { return }
        if let verdict = detachedNetwork {
            readiness.task?.cancel()
            readiness.task = nil
            await setNetwork(verdict)
        } else if egressState.run == .filtered, egressPolicy.isFiltering, readiness.network != nil {
            startReadinessCheck()
        }
    }

    var detachedNetwork: GuestNetwork? {
        guard egressState.run == .detached else { return nil }
        return egressPolicy.mode == .allowlist ? .detached : .restricted(mode: .blocked)
    }

    // A filtered run in allowlist or blocked sends no network/check, whose probes its filter would answer.
    var restrictedNetwork: GuestNetwork? {
        guard egressState.run == .filtered, egressPolicy.isFiltering else { return nil }
        guard egressPolicy.mode == .allowlist, let status = egress?.status() else {
            return .restricted(mode: egressPolicy.mode)
        }
        if status.upstreamSilent {
            return .noDNS(reason: "the network's DNS proxy did not answer the machine's filter")
        }
        if status.isolated {
            return .isolated(reason: "allowed connections off the network got no answer for 30 seconds")
        }
        return .restricted(mode: .allowlist)
    }

    // A detached run joins no network after a wake or a lost attachment; a rejoin keeps it detached.
    var isEgressDetached: Bool {
        egressState.run == .detached
    }

    // What a save of the run records, which its resume keeps (ADR-0086 decision 3).
    var savedNetworkPath: SavedNetworkPath {
        egressState.run?.saved ?? .direct
    }
}
