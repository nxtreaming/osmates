import Foundation
import OSMatesDomain

// Snapshots of running machines on their policy's schedule (ADR-0079). An hour or a day counts from the newest
// scheduled snapshot in the manifests, so that a restart resets nothing, or from the last attempt that failed; a
// machine that starts, stops or is paused waits, and so does a due snapshot while the Mac is hot or short of memory,
// up to half an hour past its time (ADR-0170).
public actor AutomaticSnapshots {
    private let supervisor: VirtualMachineSupervisor
    private let library: MachineLibrary
    private let interval: Duration
    // None while an update drains (ADR-0093 point 7).
    private let gate: UpdateGate
    private let condition: @Sendable () async -> HostCondition
    private let log: @Sendable (String) -> Void
    // When each machine was first seen running, for one without a scheduled snapshot yet.
    private var runningSince: [VirtualMachineID: Date] = [:]
    // A failed attempt waits a whole interval too, so that a failure that lasts is one event an interval.
    private var failedAt: [VirtualMachineID: Date] = [:]
    // Due snapshots that wait for the Mac, each logged once a wait.
    private var waiting: Set<VirtualMachineID> = []

    public init(
        supervisor: VirtualMachineSupervisor, library: MachineLibrary, interval: Duration = .seconds(60),
        gate: UpdateGate = UpdateGate(), condition: @escaping @Sendable () async -> HostCondition = { .calm },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.gate = gate
        self.condition = condition
        self.log = log
        self.supervisor = supervisor
        self.library = library
        self.interval = interval
    }

    // Until cancelled.
    public func run() async {
        while !Task.isCancelled {
            await check(now: .now)
            try? await Task.sleep(for: interval)
        }
    }

    // A machine in a worker of another build has no state here, so it waits too (ADR-0093 point 14).
    public func check(now: Date) async {
        guard gate.allowsAutomaticSnapshots else { return }
        let machines = (try? await library.machines()) ?? []
        let host = await condition()
        var running: Set<VirtualMachineID> = []
        for machine in machines where machine.snapshotPolicy.schedule != .never && !machine.isEphemeral {
            guard await supervisor.state(of: machine.id)?.state == .running else { continue }
            running.insert(machine.id)
            let since = runningSince[machine.id] ?? now
            runningSince[machine.id] = since
            let snapshots = (try? await library.snapshots(of: machine)) ?? []
            let scheduled = snapshots.filter { $0.origin.kind == .schedule }.map(\.createdAt).max()
            let last = [scheduled, failedAt[machine.id]].compactMap(\.self).max()
            let schedule = machine.snapshotPolicy.schedule
            guard schedule.isDue(lastScheduled: last, runningSince: since, now: now) else { continue }
            if host.holdsScheduledWork, let interval = schedule.interval,
                now.timeIntervalSince(last ?? since) < interval + HostCondition.longestWait
            {
                if waiting.insert(machine.id).inserted {
                    log("The scheduled snapshot of \(machine.name) waits: \(host.reason ?? host.description)")
                }
                continue
            }
            waiting.remove(machine.id)
            failedAt[machine.id] = await take(machine) ? nil : now
        }
        runningSince = runningSince.filter { running.contains($0.key) }
        waiting = waiting.filter { running.contains($0) }
        let ids = Set(machines.map(\.id))
        failedAt = failedAt.filter { ids.contains($0.key) }
    }

    // A failure is an event (ADR-0079 point 3). False when none was taken.
    private func take(_ machine: MachineConfiguration) async -> Bool {
        let origin = SnapshotOrigin.schedule(machine.snapshotPolicy.schedule)
        switch await AutomaticSave.take(machine, origin: origin, on: supervisor) {
        case .saved:
            return true
        case .failed(let error):
            await supervisor.announce(.automaticSnapshotFailed(reason: AutomaticSave.reason(error)), for: machine)
            return false
        }
    }
}
