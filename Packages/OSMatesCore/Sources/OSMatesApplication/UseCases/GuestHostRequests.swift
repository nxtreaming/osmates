import Foundation
import OSMatesDomain

// osmatesd's answers to programs in a guest that ask for their machine's snapshots, reverts and restarts, relayed by
// the machine's worker (ADR-0131 point 7). The guest never raises a question; nothing is notified.
public actor GuestHostRequests {
    public struct Timing: Sendable {
        // How long a revert or a restart waits for the agent to take its answer before it goes on.
        public var answerWait: Duration
        // How long a revert or a restart then waits for the programs followed from the Mac to end.
        public var followersWait: Duration
        // Refusals while the switch is off are recorded at most once in this long, on `clock`.
        public var refusalSummary: Duration
        public var clock: any Clock<Duration>

        public init(
            answerWait: Duration = .seconds(3), followersWait: Duration = .seconds(10),
            refusalSummary: Duration = GuestCallTally.every, clock: any Clock<Duration> = ContinuousClock()
        ) {
            self.answerWait = answerWait
            self.followersWait = followersWait
            self.refusalSummary = refusalSummary
            self.clock = clock
        }
    }

    private let supervisor: VirtualMachineSupervisor
    private let library: MachineLibrary
    private let gate: UpdateGate
    private let access: AgentAccess?
    private let audit: (any AuditRecorder)?
    private let timing: Timing
    private var refusals: [VirtualMachineID: GuestCallTally] = [:]
    private var summaries: [VirtualMachineID: Task<Void, Never>] = [:]

    public init(
        supervisor: VirtualMachineSupervisor, library: MachineLibrary, gate: UpdateGate, access: AgentAccess?,
        audit: (any AuditRecorder)?, timing: Timing = Timing()
    ) {
        self.supervisor = supervisor
        self.library = library
        self.gate = gate
        self.access = access
        self.audit = audit
        self.timing = timing
    }

    // Nil when the answer went through the worker already, as a revert's and a restart's do.
    public func ask(_ call: GuestHostCall, worker: Int32, for id: VirtualMachineID) async throws -> GuestHostAnswer? {
        guard await supervisor.isCurrentWorker(worker, of: id) else {
            throw ServiceError.invalidInput("Only the machine's current worker relays its programs' requests.")
        }
        let machine = await library.machine(id: id)
        let allowed: Bool
        if let machine, !machine.isEphemeral {
            allowed = await access?.guestAllowed(on: id) ?? false
        } else {
            allowed = false
        }
        if case .status = call.action {
            return status(of: machine, allowed: allowed)
        }
        guard let machine, !machine.isEphemeral else {
            refused(on: id, name: machine?.name ?? id.description)
            return .refused(GuestHostWords.notALibraryMachine)
        }
        guard allowed else {
            refused(on: id, name: machine.name)
            return .refused(GuestHostWords.switchOff(machine.name))
        }
        if case .list = call.action {
            return try await list(machine)
        }
        let ticket: AuditTicket?
        do {
            ticket = try await audit?.begin(
                Self.auditCall(call, on: machine), by: AuditActor(guest: call.caller), tool: nil)
        } catch {
            return .refused(Self.words(of: error))
        }
        let answer = await act(call, on: machine, ticket: ticket)
        if let answer {
            await audit?.end(ticket, Self.outcome(answer), detail: [:])
        }
        return answer
    }

    private func status(of machine: MachineConfiguration?, allowed: Bool) -> GuestHostAnswer {
        let notice = machine?.guestNotice?.forGuest(allowed: allowed)
        let lines = (notice ?? GuestNotice()).lines(allowed: allowed)
        return GuestHostAnswer(
            .done, lines.joined(separator: "\n"), result: GuestHostResult(allowed: allowed, notice: notice))
    }

    private func list(_ machine: MachineConfiguration) async throws -> GuestHostAnswer {
        let entries = try await library.snapshots(of: machine).takenByGuest.map(GuestSnapshotEntry.init)
        let lines =
            entries.isEmpty
            ? ["Programs in \(machine.name) have taken no snapshots."]
            : entries.map { "\($0.name) (\($0.id.uuidString.lowercased())), \($0.contents)" }
        return GuestHostAnswer(.done, lines.joined(separator: "\n"), result: GuestHostResult(snapshots: entries))
    }

    // Counted, and recorded as one event at most once a minute; nothing else is written for the call.
    private func refused(on id: VirtualMachineID, name: String) {
        var tally = refusals[id] ?? GuestCallTally()
        tally.count(at: .now)
        refusals[id] = tally
        guard summaries[id] == nil else { return }
        let (wait, clock) = (timing.refusalSummary, timing.clock)
        summaries[id] = Task {
            try? await clock.sleep(for: wait)
            await self.summarize(id, name: name)
        }
    }

    private func summarize(_ id: VirtualMachineID, name: String) async {
        summaries[id] = nil
        guard var tally = refusals[id] else { return }
        let count = tally.summary(at: .now, every: .zero)
        refusals[id] = nil
        if let count {
            await supervisor.recordGuestEvent(.guestRequestsRefused(count: count), for: id, name: name)
        }
    }

    // Steps 6 to 9: the lease, the machine's state, the launch gate, then the action's own checks. A restart's own
    // checks of the state and the gate come first in restartForGuest.
    private func act(_ call: GuestHostCall, on machine: MachineConfiguration, ticket: AuditTicket?) async
        -> GuestHostAnswer?
    {
        switch call.action {
        case .revert, .restart:
            if let holder = await supervisor.leaseHolder(of: machine.id) {
                return .refused(GuestHostWords.leaseHeld(machine.name, by: holder))
            }
        case .status, .list, .snapshot:
            break
        }
        if await supervisor.isRestartingForGuest(machine.id) {
            return .refused(GuestHostWords.restarting(machine.name))
        }
        do {
            switch call.action {
            case .snapshot(let name, let memory):
                try await supervisor.refuseUnlessRunningForGuest(machine)
                return try await snapshot(machine, name: name, memory: memory, by: call.caller)
            case .revert(let reference):
                try await supervisor.refuseUnlessRunningForGuest(machine)
                try await gate.allowLaunch()
                let target = try await library.guestSnapshot(named: reference, of: machine)
                let supervisor = self.supervisor
                return await carryOut(call, on: machine, ticket: ticket, snapshot: target.name) { answer in
                    _ = try await supervisor.revertForGuest(machine, to: target) { savedFirst in
                        let words = GuestHostWords.reverting(machine.name, to: target.name, savedFirst: savedFirst)
                        await answer(
                            GuestHostAnswer(
                                .done, words, result: GuestHostResult(snapshot: GuestSnapshotEntry(target))),
                            ["savedFirst": AuditValue(savedFirst)])
                    }
                    return "reverted"
                } failed: {
                    $0
                }
            case .restart:
                let supervisor = self.supervisor
                return await carryOut(call, on: machine, ticket: ticket, snapshot: nil) { answer in
                    let started = try await supervisor.restartForGuest(machine) {
                        await answer(GuestHostAnswer(.done, GuestHostWords.restartingNow(machine.name)), [:])
                    }
                    return started == nil ? nil : "restarted"
                } failed: {
                    "its start failed: \($0)"
                }
            case .status, .list:
                return nil
            }
        } catch {
            return .refused(Self.words(of: error))
        }
    }

    private func snapshot(_ machine: MachineConfiguration, name: String?, memory: Bool, by caller: GuestCaller)
        async throws -> GuestHostAnswer
    {
        if let name {
            try await library.checkFreeGuestName(name, of: machine)
        }
        if let refusal = try await library.snapshotRoom(for: machine, memory: memory).refusal(
            of: machine.name, by: .programs)
        {
            return .refused(refusal)
        }
        let before = try await library.snapshots(of: machine).takenByGuest
        let snapshot = try await supervisor.takeSnapshot(
            of: machine, origin: .guest(account: caller.account),
            named: name ?? SnapshotRecord.guestName(account: caller.account, at: .now), includingMemory: memory)
        let kept = Set(try await library.snapshots(of: machine).takenByGuest.map(\.id))
        let deleted = before.filter { !kept.contains($0.id) }
        await supervisor.recordGuestEvent(
            .guestRequest(action: "snapshot", snapshot: snapshot.name, outcome: "taken, \(snapshot.contents)"),
            for: machine.id, name: machine.name)
        var words =
            "Took \(snapshot.name) (\(snapshot.id.uuidString.lowercased())) of \(machine.name), "
            + "\(snapshot.contents)."
        if !deleted.isEmpty {
            words += " Its snapshot policy deleted " + deleted.map(\.name).joined(separator: ", ") + "."
        }
        return GuestHostAnswer(
            .done, words,
            result: GuestHostResult(
                snapshot: GuestSnapshotEntry(snapshot), deleted: deleted.map(GuestSnapshotEntry.init)))
    }

    // Sends osmatesd's answer through the worker, then ends the call's record with the detail given.
    private typealias Answering = @Sendable (GuestHostAnswer, [String: AuditValue]) async -> Void

    // A revert or a restart runs in a task of its own, since it ends the worker that relayed the call. The call
    // returns nil once the answer went, or the refusal when the action failed before it. A failure after the answer
    // is an event, in `failed`'s words; `action` returns its event's outcome, or nil for none. Once the answer is
    // delivered it waits for the programs followed from the Mac, so the one that asked reports its exit.
    private func carryOut(
        _ call: GuestHostCall, on machine: MachineConfiguration, ticket: AuditTicket?, snapshot: String?,
        _ action: @escaping @Sendable (_ answer: @escaping Answering) async throws -> String?,
        failed: @escaping @Sendable (String) -> String
    ) async -> GuestHostAnswer? {
        let (supervisor, audit) = (self.supervisor, self.audit)
        let (wait, followers) = (timing.answerWait, timing.followersWait)
        let answered = AnswerGate()
        let record: @Sendable (String) async -> Void = { outcome in
            await supervisor.recordGuestEvent(
                .guestRequest(action: call.action.verb, snapshot: snapshot, outcome: outcome), for: machine.id,
                name: machine.name)
        }
        Task {
            do {
                let outcome = try await action { answer, detail in
                    let delivered = await supervisor.answerGuest(call.id, answer, on: machine.id, within: wait)
                    await audit?.end(ticket, AuditOutcome(.ok), detail: detail)
                    await answered.open(nil)
                    if delivered {
                        await supervisor.waitForFollowedPrograms(of: machine.id, upTo: followers)
                    }
                }
                if let outcome {
                    await record(outcome)
                }
            } catch {
                let words = Self.words(of: error)
                if await answered.open(.refused(words)) {
                    await record(failed(words))
                }
            }
        }
        return await answered.wait()
    }

    private static func auditCall(_ call: GuestHostCall, on machine: MachineConfiguration) -> AuditCall {
        var detail: [String: AuditValue] = [
            "guestProcess": AuditValue(call.caller.process), "administrator": AuditValue(call.caller.isAdministrator),
            "accountId": AuditValue(call.caller.accountID),
        ]
        switch call.action {
        case .snapshot(let name, let memory):
            detail["memory"] = AuditValue(memory)
            if let name {
                detail["name"] = AuditValue(name)
            }
        case .revert(let snapshot):
            detail["snapshot"] = AuditValue(snapshot)
        case .status, .list, .restart:
            break
        }
        return AuditCall(
            op: "guest.\(call.action.verb)", machine: AuditMachine(id: machine.id, name: machine.name), detail: detail)
    }

    private static func outcome(_ answer: GuestHostAnswer) -> AuditOutcome {
        answer.status == .done ? AuditOutcome(.ok) : AuditOutcome(.refused, text: answer.message)
    }

    // The words of osmatesd's own refusals as they are; any other error as its explanation says it (ADR-0104).
    static func words(of error: any Error) -> String {
        guard let error = error as? ServiceError else { return String(describing: error) }
        if case .invalidInput(let words) = error {
            return words
        }
        return error.explanation.description
    }
}

// The first of the answer's ways out: the answer delivered (nil) or the refusal before it. `open` is true when the
// answer went already.
private actor AnswerGate {
    private var answer: GuestHostAnswer??
    private var waiters: [CheckedContinuation<GuestHostAnswer?, Never>] = []

    @discardableResult
    func open(_ value: GuestHostAnswer?) -> Bool {
        guard answer == nil else { return true }
        answer = .some(value)
        for waiter in waiters {
            waiter.resume(returning: value)
        }
        waiters = []
        return false
    }

    func wait() async -> GuestHostAnswer? {
        if let answer { return answer }
        return await withCheckedContinuation { waiters.append($0) }
    }
}
