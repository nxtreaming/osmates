import Foundation
import OSMatesDomain

// Restarts a library machine whose guest agent stayed silent for 3 minutes while it ran, 3 times an hour, and keeps
// the hour's restarts in `store` across osmatesd's relaunches (ADR-0158).
public actor MachineWatchdog: MachineEventSink {
    public struct Timing: Sendable {
        public var afterLoss: Duration
        // Stands still while the Mac sleeps; tests replace it.
        var clock: any Clock<Duration> = SuspendingClock()

        public init(afterLoss: Duration = Watchdog.afterLoss) {
            self.afterLoss = afterLoss
        }
    }

    public static let actor = AuditActor(kind: .osmatesd, session: "watchdog")

    private let target: any WatchdogTarget
    private let audit: (any AuditRecorder)?
    private let store: (any WatchdogRestartStore)?
    private let timing: Timing
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private let events: AsyncStream<VirtualMachineEvent>
    private let incoming: AsyncStream<VirtualMachineEvent>.Continuation

    // Machines whose agent the worker reported lost in their current run.
    private var lost: Set<VirtualMachineID> = []
    private var silences: [VirtualMachineID: (token: UUID, wait: Task<Void, Never>)] = [:]
    private var restarts: [VirtualMachineID: WatchdogRestarts] = [:]
    // A restart the supervisor let go, until its call returns.
    private var accepted: Set<VirtualMachineID> = []
    // A restart under way, until its new run runs; whichever of its failure and its run's end comes first tells it.
    private var restarting: [VirtualMachineID: RestartPhase] = [:]
    // Machines whose refusal this silence recorded: the next ones of the silence are only logged.
    private var refusalsTold: Set<VirtualMachineID> = []

    private enum RestartPhase {
        case stopping
        case starting
    }

    public init(
        target: any WatchdogTarget, audit: (any AuditRecorder)?, store: (any WatchdogRestartStore)? = nil,
        timing: Timing = Timing(), now: @escaping @Sendable () -> Date = { .now },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.target = target
        self.audit = audit
        self.store = store
        self.timing = timing
        self.now = now
        self.log = log
        (events, incoming) = AsyncStream.makeStream(
            of: VirtualMachineEvent.self, bufferingPolicy: .bufferingNewest(2000))
    }

    public nonisolated func note(_ event: VirtualMachineEvent) {
        incoming.yield(event)
    }

    // A record that cannot be read counts no restart, so the watchdog goes on without its cap's past.
    public func run() async {
        do {
            restarts = try store?.load() ?? [:]
        } catch {
            log("The watchdog's record of its restarts cannot be read: \(error)")
        }
        for await event in events {
            await take(event)
        }
        for id in Array(silences.keys) {
            end(id)
        }
    }

    private func take(_ event: VirtualMachineEvent) async {
        let id = event.machine
        switch event.kind {
        case .agentLost:
            lost.insert(id)
            await count(id)
        case .agentConnected, .restarted, .resumedFromMemory:
            end(id)
        case .deleted:
            end(id)
            restarting[id] = nil
            if restarts.removeValue(forKey: id) != nil {
                remember()
            }
        case .state(.starting, _):
            end(id)
            if restarting[id] == .stopping {
                restarting[id] = .starting
            }
        case .state(.running, _):
            restarting[id] = nil
        case .state(let state, let detail) where state.isFinal:
            end(id)
            if restarting[id] == .starting {
                restarting[id] = nil
                if state == .failed {
                    await leftStopped(id, Explanation(problem: detail ?? "It failed."))
                }
            }
        case .state(let state, _) where state != .paused:
            end(id)
        // Turned on while the agent is silent, the count starts now.
        case .settingsChanged where lost.contains(id):
            if await target.machine(id)?.watchdog == true {
                await count(id)
            } else {
                silences.removeValue(forKey: id)?.wait.cancel()
            }
        default:
            break
        }
    }

    private func end(_ id: VirtualMachineID) {
        lost.remove(id)
        refusalsTold.remove(id)
        silences.removeValue(forKey: id)?.wait.cancel()
    }

    private func count(_ id: VirtualMachineID) async {
        guard silences[id] == nil, let machine = await target.machine(id), Self.watches(machine) else { return }
        let held = await target.heldTime(of: id)
        guard silences[id] == nil, lost.contains(id) else { return }
        let token = UUID()
        silences[id] = (token, Task { await self.wait(id, token, heldBefore: held) })
    }

    // As withDeadline counts: each sleep adds the part of it osmatesd did not hold the guest.
    private func wait(_ id: VirtualMachineID, _ token: UUID, heldBefore: Duration) async {
        let clock = timing.clock
        var counted = Duration.zero
        var held = heldBefore
        while counted < timing.afterLoss {
            let rest = timing.afterLoss - counted
            let slept: Duration
            do {
                slept = try await clock.measure { try await clock.sleep(for: rest) }
            } catch {
                return
            }
            let heldNow = await target.heldTime(of: id)
            counted += max(.zero, slept - max(.zero, heldNow - held))
            held = heldNow
        }
        await due(id, token)
    }

    private func due(_ id: VirtualMachineID, _ token: UUID) async {
        guard silences[id]?.token == token else { return }
        silences[id] = nil
        guard let machine = await target.machine(id), Self.watches(machine) else { return }
        switch await target.state(of: id) {
        case .running?:
            break
        // Held as the count ended: it counts again once the hold is over.
        case .paused?:
            await count(id)
            return
        default:
            return
        }
        let at = now()
        if let number = restarts[id, default: WatchdogRestarts()].take(at: at) {
            remember()
            await restart(machine, number, at: at)
        } else {
            await stop(machine)
        }
    }

    // The audit records the call before the supervisor's checks, as any caller's; the event only once they pass.
    private func restart(_ machine: MachineConfiguration, _ number: Int, at date: Date) async {
        let call = Self.call("restartMachine", machine, restarts: number)
        let ticket = try? await audit?.begin(call, by: Self.actor, tool: nil)
        let restarted: Bool
        do {
            restarted = try await target.restart(machine) { await self.restartAccepted(machine, number) }
        } catch {
            await audit?.end(ticket, Self.outcome(of: error), detail: [:])
            // Refused before its stop, as during an update: no restart, and the silence counts again.
            guard accepted.remove(machine.id) != nil else {
                restarts[machine.id]?.forget(date)
                remember()
                await refused(machine, error)
                return
            }
            guard restarting.removeValue(forKey: machine.id) != nil else { return }
            if let state = await target.state(of: machine.id), !state.isFinal {
                log("\(machine.name)'s watchdog did not restart it: \(error)")
                await count(machine.id)
                return
            }
            await leftStopped(machine.id, Explanation(error))
            return
        }
        accepted.remove(machine.id)
        await audit?.end(ticket, restarted ? .ok : AuditOutcome(.cancelled), detail: [:])
        if !restarted {
            restarting[machine.id] = nil
        }
    }

    private func restartAccepted(_ machine: MachineConfiguration, _ number: Int) async {
        log("\(machine.name)'s guest agent did not answer for 3 minutes; restarting it, \(number) of 3 in an hour.")
        accepted.insert(machine.id)
        restarting[machine.id] = .stopping
        await target.announce(.watchdogRestarting(count: number), for: machine)
    }

    // Recorded once a silence, which lets the hang notice through (ADR-0158 point 8); a machine that paused or ended
    // meanwhile has nothing to tell.
    private func refused(_ machine: MachineConfiguration, _ error: any Error) async {
        log("\(machine.name)'s watchdog could not act: \(error)")
        if await target.state(of: machine.id) == .running, refusalsTold.insert(machine.id).inserted {
            await target.announce(.watchdogRefused(Explanation(error)), for: machine)
        }
        await count(machine.id)
    }

    // Without the restarts an hour old; a failed write is logged and leaves the count in memory.
    private func remember() {
        let at = now()
        restarts = restarts.filter { !$0.value.isOver(at: at) }
        guard let store else { return }
        do {
            try store.save(restarts)
        } catch {
            log("The watchdog's record of its restarts cannot be written: \(error)")
        }
    }

    private func leftStopped(_ id: VirtualMachineID, _ failure: Explanation) async {
        guard let machine = await target.machine(id) else { return }
        log("\(machine.name)'s watchdog stopped it, and it did not start again: \(failure)")
        await target.announce(.watchdogLeftStopped(Watchdog.notStarted(name: machine.name, failure)), for: machine)
    }

    private func stop(_ machine: MachineConfiguration) async {
        log("\(machine.name)'s guest agent did not answer for 3 minutes a fourth time within an hour; stopping it.")
        let call = Self.call("stop", machine, restarts: Watchdog.restartsPerHour)
        let ticket = try? await audit?.begin(call, by: Self.actor, tool: nil)
        do {
            try await target.stop(machine)
            await audit?.end(ticket, .ok, detail: [:])
            await target.announce(.watchdogLeftStopped(Watchdog.leftStopped(name: machine.name)), for: machine)
        } catch {
            await audit?.end(ticket, Self.outcome(of: error), detail: [:])
            if let state = await target.state(of: machine.id), !state.isFinal {
                await refused(machine, error)
            } else {
                log("\(machine.name)'s watchdog could not stop it: \(error)")
            }
        }
    }

    // A temporary machine is deleted when it stops, so there is nothing to start again.
    private static func watches(_ machine: MachineConfiguration) -> Bool {
        machine.watchdog == true && !machine.isEphemeral
    }

    private static func call(_ op: String, _ machine: MachineConfiguration, restarts: Int) -> AuditCall {
        AuditCall(
            op: op, machine: AuditMachine(id: machine.id, name: machine.name),
            detail: [
                "silence": AuditValue(Int(Watchdog.silence.components.seconds)),
                "restartsInHour": AuditValue(restarts),
            ])
    }

    private static func outcome(of error: any Error) -> AuditOutcome {
        AuditOutcome(.failed, error: (error as? ServiceError)?.caseName, text: String(describing: error))
    }
}
