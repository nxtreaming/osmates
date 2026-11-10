import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// osmatesd's one writer of the trail: files, chain, retention, records that wait and those it could not write, and its
// heads (ADR-0098 points 5 to 9).
@Suite(.timeLimit(.minutes(1))) struct AuditTrailTests {
    let store = FakeAuditStore()
    let heads = FakeAuditHeads()
    let clock = TestClock()

    static let person = AuditActor(kind: .cli, session: "600@1")
    static let agent = AuditActor(kind: .agent, session: "500@1", client: "claude-code", clientKind: "team")

    func trail(
        retention: AuditRetention = AuditRetention(),
        timing: AuditTrail.Timing = AuditTrail.Timing(
            lockRetry: .milliseconds(20), agentWait: .seconds(5), reopen: .milliseconds(50)),
        pid: Int32 = 4242
    ) -> AuditTrail {
        let clock = clock
        return AuditTrail(
            store: store, heads: heads,
            identity: AuditTrail.Identity(build: "abc", version: "1.0", processIdentifier: pid, account: "dat"),
            retention: retention, timing: timing, now: { clock.now })
    }

    func call(_ op: String = "deleteMachine", startsJob: Bool = false) -> AuditCall {
        AuditCall(op: op, machine: AuditMachine(name: "dev"), detail: ["n": 1], startsJob: startsJob)
    }

    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    func verify() -> AuditVerification {
        AuditChain.verify(store.auditFiles, heads: [], now: clock.now)
    }

    @Test func startsAFileThatFollowsThePrevious() async throws {
        let first = trail()
        await first.open()
        _ = try await first.begin(call(), by: Self.person, tool: nil)
        await first.close()
        #expect(store.files.values.allSatisfy { $0.flag == .immutable })

        let second = trail()
        await second.open()
        let records = store.records
        let file = try #require(records.last)
        #expect(file.type == .file && file.seq == 3)
        #expect(file.detail["previous"] == AuditValue(store.names[0]) && file.detail["previousSeq"] == 2)
        #expect(file.detail["found"] == "complete" && file.detail["pid"] == 4242)
        #expect(store.files[store.names[1]]?.flag == .appendOnly)
        #expect(verify().problems.isEmpty)

        // A crash leaves its file with UF_APPEND and maybe an incomplete line, which the next start seals.
        store.setData((store.files[store.names[1]]?.data ?? Data()) + Data(#"{"by":"#.utf8), of: store.names[1])
        let third = trail()
        await third.open()
        #expect(store.files[store.names[1]]?.flag == .immutable)
        #expect(store.records.last?.detail["found"] == "incomplete")
        #expect(store.records.last?.seq == 4)
        let verification = verify()
        #expect(verification.problems.isEmpty, "\(verification.problems)")
    }

    @Test func numbersAndChainsAcrossRotation() async throws {
        let trail = trail(retention: AuditRetention(fileSize: 1200))
        await trail.open()
        for _ in 0..<12 {
            _ = try await trail.begin(call(), by: Self.person, tool: nil)
        }
        #expect(store.names.count > 2)
        clock.advance(minutes: 24 * 60)
        let files = store.names.count
        _ = try await trail.begin(call(), by: Self.person, tool: nil)
        #expect(store.names.count == files + 1)
        for name in store.names {
            let first = try #require(AuditFile.firstSeq(of: name))
            #expect(store.records.first { $0.seq == first }?.type == .file, "\(name)")
        }
        let verification = verify()
        #expect(verification.problems.isEmpty, "\(verification.problems)")
        #expect(verification.last == UInt64(store.records.count))
    }

    @Test func prunesWithARecordFirst() async throws {
        let first = trail()
        await first.open()
        _ = try await first.begin(call(), by: Self.person, tool: nil)
        await first.close()
        let old = store.names[0]
        clock.advance(minutes: 91 * 24 * 60)

        let second = trail()
        await second.open()
        #expect(!store.names.contains(old))
        let prune = try #require(store.records.first { $0.type == .prune })
        #expect(prune.detail["file"] == AuditValue(old) && prune.detail["first"] == 1 && prune.detail["last"] == 2)
        #expect(prune.detail["reason"] == "older than 90 days")
        let verification = verify()
        #expect(verification.problems.isEmpty, "\(verification.problems)")
        #expect(verification.prunes.map(\.file) == [old])
    }

    // Retention's housekeeping never stops the trail: a file it cannot remove stays, said once.
    @Test func goesOnWhenRetentionCannotRemoveAFile() async throws {
        let first = trail()
        await first.open()
        _ = try await first.begin(call(), by: Self.person, tool: nil)
        await first.close()
        let old = store.names[0]
        clock.advance(minutes: 91 * 24 * 60)
        store.failRemovals("Operation not permitted")

        let second = trail()
        await second.open()
        #expect(store.names.contains(old))
        #expect(try await second.begin(call(), by: Self.agent, tool: nil) != nil, "agents go on")
        var prunes = store.records.filter { $0.type == .prune }
        #expect(prunes.count == 2, "\(prunes)")
        #expect(prunes.first?.detail["file"] == AuditValue(old) && prunes.first?.outcome == nil)
        #expect(prunes.last?.outcome == AuditOutcome(.failed, error: "remove", text: "Operation not permitted"))

        clock.advance(minutes: 24 * 60)
        _ = try await second.begin(call(), by: Self.person, tool: nil)
        #expect(store.names.count == 3)
        prunes = store.records.filter { $0.type == .prune }
        #expect(prunes.count == 2, "not again at the next file")
        let verification = verify()
        #expect(verification.problems.isEmpty && verification.prunes.isEmpty, "\(verification)")
    }

    @Test func opensAgainAfterItCouldNotAndCountsWhatItMissed() async throws {
        let first = trail()
        await first.open()
        await first.close()
        store.failReads("Input/output error")
        let second = trail()
        await second.open()
        _ = try await second.begin(call(), by: Self.person, tool: nil)
        await #expect(throws: ServiceError.auditUnavailable("Input/output error")) {
            try await second.begin(call(), by: Self.agent, tool: nil)
        }

        store.failReads(nil)
        try await Task.sleep(for: .milliseconds(100))
        _ = try await second.begin(call(), by: Self.person, tool: nil)
        try await eventually { store.names.count == 2 }
        _ = try await second.begin(call("startMachine"), by: Self.agent, tool: nil)
        let records = store.records
        let gap = try #require(records.first { $0.type == .gap })
        #expect(gap.detail["count"] == 2 && gap.detail["reason"] == "Input/output error")
        #expect(records.last?.op == "startMachine")
        #expect(verify().problems.isEmpty, "\(verify().problems)")
    }

    // A file moved away and no next file: the trail fails, and opens again once it can.
    @Test func failsAndOpensAgainWhenItCannotBeginTheNextFile() async throws {
        let trail = trail()
        await trail.open()
        _ = try await trail.begin(call(), by: Self.person, tool: nil)
        store.moveCurrent()
        store.fail("No space left on device")
        _ = try await trail.begin(call(), by: Self.person, tool: nil)
        await #expect(throws: ServiceError.auditUnavailable("No space left on device")) {
            try await trail.begin(call(), by: Self.agent, tool: nil)
        }

        store.fail(nil)
        try await Task.sleep(for: .milliseconds(100))
        _ = try await trail.begin(call(), by: Self.person, tool: nil)
        try await eventually { await trail.snapshot().file != nil }
        #expect(try await trail.begin(call(), by: Self.agent, tool: nil) != nil)
        let gap = try #require(store.records.first { $0.type == .gap })
        #expect(gap.detail["count"] == 2)
    }

    @Test func keepsAtMost1000RecordsWaiting() async throws {
        store.holdElsewhere(true)
        let trail = trail()
        for _ in 0...AuditTrail.maximumWaiting {
            _ = try await trail.begin(call(), by: Self.person, tool: nil)
        }
        store.holdElsewhere(false)
        try await eventually { store.records.count == AuditTrail.maximumWaiting + 2 }
        let records = store.records
        #expect(records[0].type == .file && records[1].type == .gap)
        #expect(records[1].detail["count"] == 1)
        #expect(records[1].detail["reason"] == "more than 1000 records waited for the trail to open")
        #expect(records.dropFirst(2).allSatisfy { $0.type == .call })
    }

    // A file another process put in the folder with a seq no record can follow is passed over and named.
    @Test func passesOverASeqNoRecordCanFollow() async throws {
        let first = trail()
        await first.open()
        _ = try await first.begin(call(), by: Self.person, tool: nil)
        await first.close()
        let planted = "999999999999-2026-10-28T00-00-00Z.jsonl"
        let record = AuditRecord(
            seq: .max, time: AuditRecord.time(clock.now), type: .file, by: .osmatesd, prev: AuditLine.genesis)
        store.setData(try AuditLine.encode(record).line, of: planted)

        let second = trail()
        await second.open()
        let file = try #require(store.records.last { $0.type == .file && $0.seq < .max })
        #expect(file.seq == 3 && file.detail["previous"] == AuditValue(store.names[0]))
        #expect(
            file.detail["found"]
                == AuditValue("\(planted) line 1 holds record 18446744073709551615, which no record can follow"))
        #expect(try await second.begin(call(), by: Self.agent, tool: nil) != nil)
        #expect(
            verify().problems.contains { $0.kind == .missing && $0.detail.contains(planted) }, "\(verify().problems)")
    }

    @Test func keepsRecordsWaitingWhileTheTrailOpens() async throws {
        store.holdElsewhere(true)
        let trail = trail()
        let ticket = try await trail.begin(call(), by: Self.person, tool: nil)
        await trail.end(ticket, .ok, detail: [:])
        #expect(store.records.isEmpty)
        store.holdElsewhere(false)
        try await eventually { store.records.count == 3 }
        #expect(store.records.map(\.type) == [.file, .call, .result])
        #expect(store.records.last?.ref == 2)
    }

    @Test func writesAGapAfterRecordsItCouldNotWrite() async throws {
        let trail = trail()
        await trail.open()
        store.fail("No space left on device")
        for _ in 0..<3 {
            _ = try await trail.begin(call(), by: Self.person, tool: nil)
        }
        store.fail(nil)
        _ = try await trail.begin(call("startMachine"), by: Self.person, tool: nil)
        let records = store.records
        #expect(records.map(\.type) == [.file, .gap, .call])
        #expect(records[1].detail["count"] == 3 && records[1].detail["reason"] == "No space left on device")
        #expect(records[2].op == "startMachine")
    }

    @Test func refusesAnAgentWhenItCannotWrite() async throws {
        let trail = trail()
        await trail.open()
        store.fail("No space left on device")
        await #expect(throws: ServiceError.auditUnavailable("No space left on device")) {
            try await trail.begin(call(), by: Self.agent, tool: AuditToolCall(name: "vm_delete", call: "4"))
        }
        store.fail(nil)
        let ticket = try await trail.begin(call(), by: Self.agent, tool: AuditToolCall(name: "vm_delete", call: "4"))
        #expect(ticket != nil)
        #expect(store.records.last?.tool == AuditToolCall(name: "vm_delete", call: "4"))
    }

    @Test func waitsUpTo5SecondsForTheTrailBeforeRefusingAnAgent() async throws {
        store.holdElsewhere(true)
        let waitClock = ManualClock()
        var timing = AuditTrail.Timing(lockRetry: .milliseconds(20), agentWait: .milliseconds(300))
        timing.agentWaitClock = waitClock
        let trail = trail(timing: timing)
        let refused = Task { try await trail.begin(call(), by: Self.agent, tool: nil) }
        try await eventually { waitClock.sleepers == 1 }
        waitClock.advance(by: .milliseconds(280))
        try await eventually { waitClock.sleepers == 1 }
        waitClock.advance(by: .milliseconds(20))
        await #expect(throws: ServiceError.self) { try await refused.value }
        #expect(store.records.isEmpty)

        let waiting = Task { try await trail.begin(call(), by: Self.agent, tool: nil) }
        try await eventually { waitClock.sleepers == 1 }
        store.holdElsewhere(false)
        try await eventually { await trail.snapshot().file != nil }
        waitClock.advance(by: .milliseconds(20))
        #expect(try await waiting.value != nil)
        #expect(store.records.map(\.type) == [.file, .call])
    }

    @Test func waitsForTheLockOfAnotherOsmatesd() async throws {
        store.holdElsewhere(true)
        let trail = trail()
        let opening = Task { await trail.open() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await trail.snapshot().file == nil)
        store.holdElsewhere(false)
        await opening.value
        #expect(await trail.snapshot().file == store.names.first)
        #expect(store.isLocked)
    }

    @Test func startsANewFileWhenItsFileMovedOrChangedSize() async throws {
        let trail = trail()
        await trail.open()
        _ = try await trail.begin(call(), by: Self.person, tool: nil)
        store.moveCurrent()
        _ = try await trail.begin(call(), by: Self.person, tool: nil)
        let moved = try #require(store.records.first { $0.type == .file && $0.seq > 1 })
        #expect(moved.detail["found"] == "the file was moved or removed")

        store.appendElsewhere(Data("forged\n".utf8))
        _ = try await trail.begin(call(), by: Self.person, tool: nil)
        let changed = try #require(store.records.last { $0.type == .file })
        #expect(changed.detail["found"] == "7 bytes osmatesd did not write were added to the file")
        #expect(store.records.last?.type == .call)
    }

    @Test func linksAJobsEndToItsCallWhenItEndsFirst() async throws {
        let trail = trail()
        await trail.open()
        let ticket = try await trail.begin(call("exec", startsJob: true), by: Self.agent, tool: nil)
        let status = JobStatus(
            id: JobID(), kind: .execute, summary: "", machine: "dev", state: .succeeded,
            result: .process(GuestProcessState(isRunning: false, exitCode: 0)), output: [.standardOutput: 3])
        await trail.jobEnded(status, ticket: ticket)
        await trail.end(ticket, .ok, detail: ["job": AuditValue(status.id.description)])
        let records = store.records
        #expect(records.map(\.type) == [.file, .call, .job, .result])
        #expect(records[2].ref == 2 && records[3].ref == 2)
        #expect(records[2].job == status.id && records[2].detail["exitCode"] == 0)
        #expect(records[2].detail["stdoutBytes"] == 3 && records[2].outcome?.result == .ok)
    }

    // A recording's index lines name the seq of the call they belong to (ADR-0101 point 3).
    @Test func returnsTheCallsSeqInItsTicket() async throws {
        let trail = trail()
        await trail.open()
        _ = try await trail.begin(call(), by: Self.person, tool: nil)
        let ticket = try #require(try await trail.begin(call("exec", startsJob: true), by: Self.agent, tool: nil))
        let seq = try #require(ticket.seq)
        #expect(store.records.last?.seq == seq && store.records.last?.type == .call)
        // The trail keys its tickets by their number, which a ticket with its seq and one without share.
        await trail.end(AuditTicket(ticket.rawValue), .ok, detail: [:])
        let status = JobStatus(
            id: JobID(), kind: .execute, summary: "", machine: "dev", state: .succeeded,
            result: .process(GuestProcessState(isRunning: false, exitCode: 0)))
        await trail.jobEnded(status, ticket: ticket)
        #expect(store.records.suffix(2).map(\.ref) == [seq, seq])
        #expect(store.records.suffix(2).map(\.type) == [.result, .job])
    }

    @Test func writesRecordingRecordsInOrder() async throws {
        let trail = trail()
        await trail.open()
        let id = RecordingID()
        let machine = AuditMachine(id: VirtualMachineID(), name: "dev")
        await trail.recording(.opened(id, machine: machine, session: "500@1", setting: .on))
        await trail.recording(
            .closed(id, machine: machine, reason: .sessionEnded, calls: 2, files: 3, bytes: 400, sha256: "ab"))
        await trail.recording(.removed(id, machine: machine, reason: "age"))
        let records = store.records.suffix(3)
        #expect(records.map(\.op) == ["recordingOpened", "recordingClosed", "recordingRemoved"])
        #expect(records.allSatisfy { $0.type == .event && $0.by == .osmatesd && $0.machine == machine })
        #expect(records.allSatisfy { $0.detail["recording"] == AuditValue(id.description) })
        #expect(Array(records)[1].detail["sha256"] == "ab")
        #expect(verify().problems.isEmpty)
    }

    // Awaited before the trail closes, a recording's close lands in its file.
    @Test func anchorsRecordingsClosedAtExit() async throws {
        let trail = trail()
        await trail.open()
        let id = RecordingID()
        await trail.recording(
            .closed(
                id, machine: AuditMachine(name: "dev"), reason: .osmatesdExit, calls: 1, files: 1, bytes: 10,
                sha256: "cd"))
        await trail.close()
        #expect(store.records.contains { $0.op == "recordingClosed" && $0.detail["reason"] == "osmatesdExit" })
    }

    @Test func addsOriginEphemeralAndCreatorFromTheNote() async throws {
        let trail = trail()
        await trail.open()
        let source = VirtualMachineID()
        var clone = MachineConfiguration(
            name: "dev-run-1", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "dat"))
        clone.isEphemeral = true
        clone.creator = "claude-key"
        clone.origin = MachineOrigin(machine: source, name: "dev", snapshot: "clean")
        trail.note(.event(VirtualMachineEvent(sequence: 1, machine: clone.id, name: clone.name, kind: .created), clone))
        try await eventually { store.records.count == 2 }
        let created = try #require(store.records.last)
        #expect(created.type == .event && created.op == "created")
        #expect(created.machine == AuditMachine(id: clone.id, name: "dev-run-1"))
        #expect(created.detail["origin"] == "dev@clean" && created.detail["originID"] == AuditValue(source.description))
        #expect(created.detail["ephemeral"] == true && created.detail["creator"] == "claude-key")
    }

    // A share's comparison is one event and a record a file, in the event's order (ADR-0168).
    @Test func writesARecordForEachReturnPathAShareChanged() async throws {
        let trail = trail()
        await trail.open()
        let id = VirtualMachineID()
        let changes = [".git/config", ".git/hooks/pre-commit", ".vscode/tasks.json"].map {
            ReturnPathChange(share: "repo", folder: "/Users/dat/repo", path: $0, kind: .changed, groups: [.hooks])
        }
        let report = ReturnPathReport(moment: .stop, changes: changes)
        trail.note(
            .event(VirtualMachineEvent(sequence: 1, machine: id, name: "deb", kind: .returnPathsChanged(report)), nil))
        try await eventually { store.records.count == 4 }
        let lines = store.records.suffix(3)
        #expect(lines.allSatisfy { $0.type == .event && $0.op == "returnPathChanged" && $0.machine?.id == id })
        #expect(lines.map(\.detail["path"]) == [".git/config", ".git/hooks/pre-commit", ".vscode/tasks.json"])
        #expect(lines.first?.detail["folder"] == "/Users/dat/repo" && lines.first?.detail["at"] == "stop")
    }

    @Test func publishesHeadsAtFilesSessionEndsEachMinute1000RecordsAndClose() async throws {
        let trail = trail()
        await trail.open()
        #expect(heads.published.count == 1)
        await trail.session(Self.agent, opened: true, detail: [:])
        await trail.session(Self.agent, opened: false, detail: [:])
        #expect(heads.published.count == 2)
        #expect(heads.published.last?.seq == 3)
        for _ in 0..<999 {
            _ = try await trail.begin(call(), by: Self.person, tool: nil)
        }
        #expect(heads.published.count == 2)
        _ = try await trail.begin(call(), by: Self.person, tool: nil)
        #expect(heads.published.count == 3)
        clock.advance(minutes: 0.5)
        _ = try await trail.begin(call(), by: Self.person, tool: nil)
        #expect(heads.published.count == 3)
        clock.advance(minutes: 0.6)
        _ = try await trail.begin(call(), by: Self.person, tool: nil)
        #expect(heads.published.count == 4)
        await trail.close()
        #expect(heads.published.count == 5)
        let head = try #require(heads.published.last)
        #expect(head.seq == UInt64(store.records.count) && head.file == store.names.last)
        #expect(AuditChain.verify(store.auditFiles, heads: heads.published, now: clock.now).problems.isEmpty)
    }
}
