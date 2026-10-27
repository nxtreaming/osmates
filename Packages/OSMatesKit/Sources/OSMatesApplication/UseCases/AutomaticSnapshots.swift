import Foundation
import OSMatesDomain

// Snapshots of running machines on their policy's schedule (ADR-0079). An hour or a day counts from the newest
// scheduled snapshot in the manifests, so that a restart resets nothing, or from the last attempt that failed; a
// machine that starts, stops or is paused waits.
public actor AutomaticSnapshots {
    private let supervisor: VirtualMachineSupervisor
    private let library: MachineLibrary
    private let interval: Duration
    // None while an update drains (ADR-0093 point 7).
    private let gate: UpdateGate
    // When each machine was first seen running, for one without a scheduled snapshot yet.
    private var runningSince: [VirtualMachineID: Date] = [:]
    // A failed attempt waits a whole interval too, so that a failure that lasts is one event an interval.
    private var failedAt: [VirtualMachineID: Date] = [:]

    public init(
        supervisor: VirtualMachineSupervisor, library: MachineLibrary, interval: Duration = .seconds(60),
        gate: UpdateGate = UpdateGate()
    ) {
        self.gate = gate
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
        var running: Set<VirtualMachineID> = []
        for machine in machines where machine.snapshotPolicy.schedule != .never && !machine.isEphemeral {
            guard await supervisor.state(of: machine.id)?.state == .running else { continue }
            running.insert(machine.id)
            let since = runningSince[machine.id] ?? now
            runningSince[machine.id] = since
            let snapshots = (try? await library.snapshots(of: machine)) ?? []
            let scheduled = snapshots.filter { $0.origin.kind == .schedule }.map(\.createdAt).max()
            let last = [scheduled, failedAt[machine.id]].compactMap(\.self).max()
            guard machine.snapshotPolicy.schedule.isDue(lastScheduled: last, runningSince: since, now: now) else {
                continue
            }
            failedAt[machine.id] = await take(machine) ? nil : now
        }
        runningSince = runningSince.filter { running.contains($0.key) }
        let ids = Set(machines.map(\.id))
        failedAt = failedAt.filter { ids.contains($0.key) }
    }

    // A memory snapshot that fails is taken again without memory; a failure is an event, and so is memory the machine
    // refuses (ADR-0079 point 13). False when none was taken.
    private func take(_ machine: MachineConfiguration) async -> Bool {
        let origin = SnapshotOrigin.schedule(machine.snapshotPolicy.schedule)
        var refusal: String?
        do {
            _ = try await supervisor.takeSnapshot(
                of: machine, origin: origin, includingMemory: machine.snapshotPolicy.includesMemory)
            return true
        } catch {
            guard machine.snapshotPolicy.includesMemory else {
                await supervisor.announce(.automaticSnapshotFailed(reason: Self.reason(error)), for: machine)
                return false
            }
            if case .memoryNotSaved(_, let reason) = error as? ServiceError {
                refusal = reason
            }
        }
        do {
            _ = try await supervisor.takeSnapshot(of: machine, origin: origin, includingMemory: false)
            if let refusal {
                await supervisor.announce(.automaticSnapshotWithoutMemory(reason: refusal), for: machine)
            }
            return true
        } catch {
            await supervisor.announce(.automaticSnapshotFailed(reason: Self.reason(error)), for: machine)
            return false
        }
    }

    private static func reason(_ error: any Error) -> String {
        (error as? ServiceError)?.description ?? String(describing: error)
    }
}
