import Foundation
import OSMatesDomain

// Updates (ADR-0093).
extension VirtualMachineSupervisor {
    // An announcement older than this, of a bundle whose lock is free, is of a worker that ended.
    static let foreignAnnouncementLimit = Duration.seconds(30)

    // A worker of another build, or one of this build that has not rejoined, holds the bundle: starting, changing or
    // deleting it would meet the machine it runs (ADR-0093 point 14).
    func refuseHeldElsewhere(_ machine: MachineConfiguration) async throws {
        if let held = foreign[machine.id], !held.worker.state.isFinal {
            throw ServiceError.machineInUse(machine.name, holder: Self.lock(of: held.worker))
        }
        guard let holder = await library.holder(of: machine.id) else { return }
        if let record = records[machine.id], record.isWorker(holder.pid) { return }
        throw ServiceError.machineInUse(machine.name, holder: holder)
    }

    private static func lock(of worker: ForeignWorker) -> WorkerLock {
        WorkerLock(pid: worker.pid, build: worker.build, machine: worker.machine, name: worker.name)
    }

    // A worker of another build keeps its machine until `end` or its own quit; none of this osmatesd's requests reach
    // it but those.
    // One whose owner ended while osmatesd was away is asked to shut down, once (ADR-0124 point 9).
    public func announce(_ worker: ForeignWorker, control: any ForeignControl) {
        let before = foreign[worker.machine]?.worker.state
        foreign[worker.machine] = ForeignMachine(worker: worker, control: control, seen: .now)
        if before != worker.state {
            append(
                .state(worker.state, detail: Self.foreignDetail(worker)), for: worker.machine, name: worker.name)
        }
        if !worker.state.isFinal, ownerGone.contains(worker.machine) {
            endOwnedForeign(worker.machine)
        }
    }

    func endOwnedForeign(_ id: VirtualMachineID) {
        ownerGone.remove(id)
        Task { _ = try? await endForeign(id, .shutDown) }
    }

    private static func foreignDetail(_ worker: ForeignWorker) -> String {
        "It runs in a worker of OSMates \(worker.build) (process \(worker.pid)); suspend or stop it to finish the update."
    }

    // Once its lock is free and it said it ended, or said nothing for `foreignAnnouncementLimit`; an ephemeral machine
    // goes then, as at its stop here (ADR-0124 point 9).
    func pruneForeign() async {
        for (id, held) in foreign {
            let isQuiet = ContinuousClock.now - held.seen > Self.foreignAnnouncementLimit
            guard held.worker.state.isFinal || isQuiet, await library.holder(of: id) == nil else { continue }
            if foreign[id]?.seen == held.seen {
                foreign[id] = nil
                Task { await removeIfEphemeral(id) }
            }
        }
    }

    func foreignStatus(of machine: MachineConfiguration) -> VirtualMachineStatus? {
        guard let held = foreign[machine.id], records[machine.id].map({ $0.status.state.isFinal }) ?? true else {
            return nil
        }
        return VirtualMachineStatus(
            id: machine.id, name: machine.name, state: held.worker.state, workerProcessIdentifier: held.worker.pid,
            detail: Self.foreignDetail(held.worker), display: machine.display, workerBuild: held.worker.build)
    }

    func foreignRefusal(_ id: VirtualMachineID) -> ServiceError? {
        guard records[id] == nil || records[id]?.status.state.isFinal == true, let held = foreign[id],
            !held.worker.state.isFinal
        else { return nil }
        return .machineInUse(held.worker.name, holder: Self.lock(of: held.worker))
    }

    // `vm suspend`, `vm stop` and a drain end such a machine through its worker, which asks nothing (ADR-0091 point 4).
    func endForeign(_ id: VirtualMachineID, _ way: QuitWay) async throws -> Bool {
        guard records[id].map({ $0.status.state.isFinal }) ?? true, let held = foreign[id], !held.worker.state.isFinal
        else { return false }
        try await answered(by: id, call: "the end", within: timing.quickAnswer) { try await held.control.end(way) }
        return true
    }

    // An osmatesd of the installed build lists only machines in workers of another build (ADR-0093 point 6).
    public func updateItems(foreignOnly: Bool) async -> [UpdatePlan.Item] {
        await pruneForeign()
        var items = foreign.values.map { held in
            let worker = held.worker
            return UpdatePlan.Item(
                id: worker.machine.description, name: worker.name, kind: .foreignMachine, library: true,
                engine: worker.engine, engineRevision: worker.engineRevision, memory: worker.memory,
                holds: !worker.state.isFinal, state: worker.state.rawValue, refusal: worker.refusal, build: worker.build
            )
        }
        guard !foreignOnly else { return items }
        reapExitedWorkers()
        let machines = (try? await library.machines()) ?? []
        for (id, record) in records where !record.status.state.isFinal && record.installation == nil {
            guard foreign[id] == nil else { continue }
            let configuration = machines.first { $0.id == id }
            items.append(
                UpdatePlan.Item(
                    id: id.description, name: record.status.name, kind: .machine, library: configuration != nil,
                    engine: record.spec.boot.engine == .hypervisor, engineRevision: build?.engine,
                    memory: record.spec.memorySize, holds: true, state: record.status.state.rawValue,
                    refusal: await suspendRefusal(of: id, ephemeral: configuration?.isEphemeral == true)))
        }
        for creation in (try? await library.creations()) ?? [] {
            guard case .inProgress(let step, _) = status(of: creation).state else { continue }
            let holds = creation.phase != .download || records[creation.id] != nil
            items.append(
                UpdatePlan.Item(
                    id: creation.id.description, name: creation.name, kind: .creation, holds: holds,
                    state: step.description, step: holds ? .holds : .paused,
                    reason: holds ? nil : "The next osmatesd goes on with it."))
        }
        return items
    }

    // In SuspendRefusal's words, from the worker within a quick answer; nil when it can suspend now.
    private func suspendRefusal(of id: VirtualMachineID, ephemeral: Bool) async -> String? {
        guard let record = records[id] else { return SuspendRefusal.notRunning.description }
        if ephemeral {
            return "a temporary machine ends when it stops"
        }
        guard record.spec.suspension != nil else { return SuspendRefusal.noPlace.description }
        guard let control = record.control else { return SuspendRefusal.starting.description }
        do {
            let refusal = try await answered(by: id, call: "whether it can suspend", within: timing.quickAnswer) {
                try await control.suspendRefusal()
            }
            return refusal?.description
        } catch {
            return "its worker did not say whether it can: \((error as? ServiceError)?.description ?? "\(error)")"
        }
    }

    // The drain stops the downloads, which the next osmatesd goes on with as after a restart (ADR-0093 point 7).
    public func pauseCreationsForUpdate() async {
        let creations = (try? await library.creations()) ?? []
        for creation in creations where creation.phase == .download && records[creation.id] == nil {
            guard let task = activeCreations[creation.id]?.task else { continue }
            pausedForUpdate.insert(creation.id)
            task.cancel()
        }
    }

    // What runs here, for the refusal of an outdated osmatesd: "debian-13, windows-11 and 2 jobs".
    public func runningNames() async -> [String] {
        reapExitedWorkers()
        let own = records.values.filter { !$0.status.state.isFinal }.map(\.status.name)
        return (own + foreign.values.filter { !$0.worker.state.isFinal }.map(\.worker.name)).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
    }

    // Starts, or starts from its disk once the memory the update saved, which did not load, is discarded.
    public func isStarting(_ id: VirtualMachineID) -> Bool {
        records[id]?.status.state == .starting || discardingUpdatesMemory.contains(id)
    }

    // Runs by its record here, by an announcement or by another process's lock.
    public func runs(_ machine: MachineConfiguration) async -> Bool {
        if isActive(machine.id) { return true }
        if let held = foreign[machine.id], !held.worker.state.isFinal { return true }
        return await library.holder(of: machine.id) != nil
    }

    // The configured memory of what runs or starts in this osmatesd's workers, installations included, and in workers of
    // another build, which a start at login weighs (ADR-0123 point 9).
    public func memoryInUse() async -> UInt64 {
        reapExitedWorkers()
        await pruneForeign()
        let own = records.filter { !$0.value.status.state.isFinal && foreign[$0.key] == nil }.map(
            \.value.spec.memorySize)
        let others = foreign.values.filter { !$0.worker.state.isFinal }.map(\.worker.memory)
        return (own + others).reduce(0, +)
    }

    // Runs anywhere: none of this osmatesd's workers, and no other process, holds a library machine (ADR-0093 point 7).
    public func anyMachineRuns() async -> Bool {
        reapExitedWorkers()
        if records.values.contains(where: { !$0.status.state.isFinal }) { return true }
        await pruneForeign()
        if foreign.values.contains(where: { !$0.worker.state.isFinal }) { return true }
        for machine in (try? await library.machines()) ?? [] where await library.holder(of: machine.id) != nil {
            return true
        }
        return false
    }

    // A creation that copies a handed file or has a worker; a download goes on in the next osmatesd.
    public func hasHoldingCreations() async -> Bool {
        let creations = (try? await library.creations()) ?? []
        return creations.contains { creation in
            guard case .inProgress = status(of: creation).state else { return false }
            return creation.phase != .download || records[creation.id] != nil
        }
    }

    // The choices of the machine's run, which the next osmatesd's start makes again.
    public func startOptions(of machine: MachineConfiguration) -> StartOptions? {
        records[machine.id].map { choice(of: $0, for: machine) }
    }
}
