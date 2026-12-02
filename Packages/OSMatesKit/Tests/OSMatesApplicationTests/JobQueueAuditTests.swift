import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// A job's end goes to the trail with the call that started it; a copy reports the SHA-256 both ends had (ADR-0098).
extension JobQueueTests {
    @Test func recordsAJobsEndWithItsTicketAndOutputBytes() async throws {
        _ = try await runningMachine()
        let recorder = FakeAuditRecorder()
        let jobs = JobQueue(service: supervisor, output: output, host: host, startTimeout: .seconds(5), audit: recorder)
        let job = try await AuditContext.$ticket.withValue(AuditTicket(7)) {
            try await jobs.startJob(
                .execute(machine: "dev", process: GuestProcessRequest(["echo", "hello", "jobs"]), input: nil),
                media: nil)
        }
        _ = try await finished(job, in: jobs)
        try await eventually {
            recorder.entries.contains { if case .jobEnded = $0 { true } else { false } }
        }
        guard case .jobEnded(let status, let ticket)? = recorder.entries.last else {
            Issue.record("\(recorder.entries)")
            return
        }
        #expect(ticket == AuditTicket(7))
        #expect(status.id == job.id && status.state == .succeeded && status.output[.standardOutput] == 10)
        let detail = AuditDetail.jobEnd(status)
        #expect(detail["stdoutBytes"] == 10 && detail["exitCode"] == 0)
    }

    @Test func reportsAFilesSHA256() async throws {
        _ = try await runningMachine()
        host[file: "/Users/me/notes.txt"] = Data("notes".utf8)
        let pushed = try await finished(
            try await jobs.startJob(
                .transfer(
                    FileTransfer(
                        machine: "dev", direction: .push,
                        paths: FileCopy(host: "/Users/me/notes.txt", guest: "/home/me/notes.txt"))),
                media: nil))
        guard case .transfer(let push) = pushed.result else { throw TestFailure() }
        #expect(push.sha256 == AuditDigest.sha256Hex(Data("notes".utf8)))

        let pulled = try await finished(
            try await jobs.startJob(
                .transfer(
                    FileTransfer(
                        machine: "dev", direction: .pull,
                        paths: FileCopy(host: "/Users/me/back.txt", guest: "/home/me/notes.txt"))),
                media: nil))
        guard case .transfer(let pull) = pulled.result else { throw TestFailure() }
        #expect(pull.sha256 == AuditDigest.sha256Hex(Data("notes".utf8)))
    }
}

extension VirtualMachineSupervisorTests {
    // The supervisor's audited events, with a creation's machine, and the snapshots osmatesd takes and prunes by itself,
    // a session's too, reach the trail in order; a person's snapshot is the request's.
    @Test func recordsAuditedEventsAndItsOwnSnapshots() async throws {
        let recorder = FakeAuditRecorder()
        let supervisor = VirtualMachineSupervisor(
            networks: networks, launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: processes, processIdentifier: 100, version: "1.0", audit: recorder)
        var machine = try await createMachine(in: supervisor)
        machine.snapshotPolicy = SnapshotPolicy(
            beforeReverting: true, schedule: .hourly, includesMemory: false, keep: 1)
        try await store.update(machine)
        let clone = try await supervisor.clone(
            CloneRequest(source: "dev", name: "dev-run-1", isEphemeral: true, creator: "claude-key"))
        _ = try await supervisor.createSnapshot(of: "dev", named: "mine", includingMemory: false)
        let first = try await supervisor.takeSnapshot(of: machine, origin: .schedule(.hourly), includingMemory: false)
        _ = try await supervisor.takeSnapshot(of: machine, origin: .schedule(.hourly), includingMemory: false)
        let mark = AgentSessionMark(
            clientKey: "k", clientName: "claude-code",
            session: .process(MachineOwner(processIdentifier: 4242, startedAt: .now)), startedAt: .now)
        _ = try await supervisor.takeSnapshot(of: machine, origin: .agentSession(mark), includingMemory: false)
        try await supervisor.deleteMachine(named: "dev-run-1")

        let notes = recorder.notes
        let events = notes.compactMap { note -> (VirtualMachineEvent, MachineConfiguration?)? in
            if case .event(let event, let configuration) = note { (event, configuration) } else { nil }
        }
        #expect(
            events.map(\.0.kind) == [.creationStarted, .created, .created, .deleted], "\(events.map(\.0.kind))")
        #expect(events.map(\.0.machine) == [machine.id, machine.id, clone.id, clone.id])
        let made = try #require(events.first { $0.0.machine == clone.id && $0.0.kind == .created }?.1)
        #expect(made.id == clone.id && made.isEphemeral && made.creator == "claude-key" && made.origin?.name == "dev")
        let snapshots = notes.compactMap { note -> SnapshotRecord? in
            if case .snapshot(_, let snapshot) = note { snapshot } else { nil }
        }
        #expect(snapshots.map(\.origin) == [.schedule(.hourly), .schedule(.hourly), .agentSession(mark)])
        let pruned = notes.flatMap { note -> [SnapshotRecord] in
            if case .snapshotsPruned(_, let snapshots) = note { snapshots } else { [] }
        }
        #expect(pruned.map(\.id) == [first.id])
    }
}
