import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// A recording's copy of its machine's egress log: the lines written from the start of the call that opened it to its
// close, each copy at the end of a request or a job with its seq, within the budget, and what a crash cut measured
// by the next osmatesd (ADR-0101 point 17).
@Suite(.timeLimit(.minutes(1))) struct SessionRecorderEgressTests {
    let store = FakeRecordingStore()
    let source = FakeRecordingSource()
    let audit = FakeAuditRecorder()
    let log = FakeEgressLog()
    let clock = TestClock()

    static let folder = URL(filePath: "/Egress", directoryHint: .isDirectory)
    static let session = AgentSessionID.process(
        MachineOwner(processIdentifier: 500, startedAt: Date(timeIntervalSince1970: 1)))
    static let actor = AuditActor(kind: .agent, session: "500@1", client: "claude-code", clientKind: "team")
    static let machine = RecordedMachine(
        id: VirtualMachineID(), name: "dev", system: .linux, engine: .virtualization, width: 1280, height: 800,
        setting: .on, egress: .allowlist)

    init() {
        source.add(Self.machine)
    }

    var file: URL { EgressLogs.file(of: Self.machine.id, in: Self.folder) }

    func recorder(_ limits: RecordingLimits = RecordingLimits()) -> SessionRecorder {
        let clock = clock
        return SessionRecorder(
            store: store, source: source, audit: audit, egress: (log, Self.folder), limits: limits,
            now: { clock.now })
    }

    func call(_ seq: UInt64, tool: String = "vm_info", op: String = "info", startsJob: Bool = false) -> RecordedCall {
        RecordedCall(
            session: Self.session, actor: Self.actor, machine: AuditMachine(name: "dev"), seq: seq,
            tool: AuditToolCall(name: tool, call: "\(seq)"), op: op, startsJob: startsJob,
            program: startsJob ? "/usr/bin/curl" : nil)
    }

    func serve(_ recorder: SessionRecorder, _ call: RecordedCall, _ reply: RecordedReply = .ok) async {
        await recorder.willServe(call)
        await recorder.served(call.seq, reply)
    }

    func logs(_ names: String...) throws {
        try log.append(
            names.map {
                EgressRecord.dns(
                    $0, type: "A", decision: .allowed, reason: .rule, machine: Self.machine.id, at: clock.now)
            }, to: file)
    }

    var id: RecordingID? { store.ids.first }

    var lines: [RecordingIndexLine] {
        id.map(store.lines(of:)) ?? []
    }

    var copies: [RecordingIndexLine] {
        lines.filter { $0.type == .egress }
    }

    // The names in egress.jsonl, in order.
    var copied: [String] {
        get throws {
            guard let id, let data = store.data(RecordingFiles.egress, of: id) else { return [] }
            return try data.split(separator: 0x0A).map { try EgressRecord.decode(line: $0).name ?? "" }
        }
    }

    @Test func copiesTheLinesWrittenWhileItWasOpen() async throws {
        try logs("before.example")
        let recorder = recorder()
        await recorder.willServe(call(10))
        try logs("during.example")
        await recorder.served(10, .ok)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { copies.count == 1 }
        try logs("between.example")
        await serve(recorder, call(11))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { copies.count == 2 }
        try logs("closing.example")
        await recorder.sessionEnded(Self.session)
        try logs("after.example")
        await serve(recorder, call(12))

        #expect(try copied == ["during.example", "between.example", "closing.example"])
        #expect(copies.map(\.seq) == [10, 11, nil])
        #expect(copies.map(\.first) == [1, 2, 3] && copies.map(\.lines) == [1, 1, 1])
        let id = try #require(self.id)
        let data = try #require(store.data(RecordingFiles.egress, of: id))
        #expect(copies.last?.sha256 == AuditDigest.sha256Hex(data) && copies.last?.bytes == UInt64(data.count))
        #expect(data == (try log.lines(in: file)[1...3].map { $0 + Data([0x0A]) }.reduce(Data(), +)))
        #expect(lines.first?.machine?.egress == .allowlist)
        #expect(lines.last?.type == .close && lines.last?.files == 1)
    }

    // A program's first output opens the recording, after the call's network went out.
    @Test func startsWhereTheLogEndedAsTheOpeningCallBegan() async throws {
        let recorder = recorder()
        let job = JobID()
        await recorder.willServe(call(60, tool: "vm_exec", op: "exec", startsJob: true))
        try logs("curl.example")
        await recorder.output(AuditTicket(1, seq: 60), job: job, .standardOutput, Data("ok\n".utf8))
        await recorder.served(60, .ok)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { copies.count == 1 }
        #expect(try copied == ["curl.example"] && copies.first?.seq == 60)
    }

    // Lines a job's network logged after its call's reply go to that call at the job's end.
    @Test func givesAJobsLinesToItsCallAtItsEnd() async throws {
        let recorder = recorder()
        await serve(recorder, call(60, tool: "vm_exec", op: "exec", startsJob: true))
        try logs("job.example")
        let status = JobStatus(
            id: JobID(), kind: .execute, summary: "", machine: "dev", state: .succeeded,
            result: .process(GuestProcessState(isRunning: false, exitCode: 0)))
        await recorder.jobEnded(AuditTicket(1, seq: 60), status)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { copies.count == 1 }
        #expect(try copied == ["job.example"] && copies.first?.seq == 60)
    }

    @Test func copiesNothingForARefusedCall() async throws {
        let recorder = recorder()
        await recorder.willServe(call(10))
        try logs("refused.example")
        await recorder.served(10, .refused)
        await serve(recorder, call(11))
        try logs("kept.example")
        await recorder.sessionEnded(Self.session)
        #expect(try copied == ["kept.example"], "the recording opens at call 11, where the log ended then")
    }

    @Test func stopsAtItsBudgetWithOneCappedLine() async throws {
        let line = try EgressRecord.dns(
            "a.example", type: "A", decision: .allowed, reason: .rule, machine: Self.machine.id, at: clock.now
        ).line()
        let recorder = recorder(RecordingLimits(egress: UInt64(line.count * 2)))
        await serve(recorder, call(10))
        try logs("a.example", "b.example", "c.example")
        await serve(recorder, call(11))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { lines.contains { $0.type == .capped } }
        let reads = log.reads
        try logs("d.example")
        await recorder.sessionEnded(Self.session)
        #expect(try copied == ["a.example", "b.example"])
        #expect(lines.filter { $0.type == .capped }.map(\.budget) == [.egress])
        #expect(log.reads == reads, "a spent budget reads no more")
    }

    @Test func capsALineThatComesOnceTheBudgetIsFull() async throws {
        let line = try EgressRecord.dns(
            "a.example", type: "A", decision: .allowed, reason: .rule, machine: Self.machine.id, at: clock.now
        ).line()
        let recorder = recorder(RecordingLimits(egress: UInt64(line.count)))
        await serve(recorder, call(10))
        try logs("a.example")
        await serve(recorder, call(11))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { copies.count == 1 }
        #expect(!lines.contains { $0.type == .capped }, "full, with nothing past it yet")
        try logs("b.example")
        await recorder.sessionEnded(Self.session)
        #expect(try copied == ["a.example"])
        #expect(lines.filter { $0.type == .capped }.map(\.budget) == [.egress])
    }

    @Test func saysWhenTheLogRotatedAwayLinesItHadNotCopied() async throws {
        try logs("before.example")
        let recorder = recorder()
        await serve(recorder, call(10))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { log.reads == 1 }
        try logs("gone.example")
        log.rotateAway(2, of: file)
        try logs("kept.example")
        await serve(recorder, call(11))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { copies.count == 1 }
        #expect(try copied == ["kept.example"])
        let missed = try #require(lines.first { $0.type == .missed })
        #expect(missed.what == "egress.jsonl" && missed.seq == 11 && missed.reason?.contains("rotated") == true)
    }

    // The log is a file another process of the person's may have written.
    @Test func leavesOutLinesThatAreNoRecordOfItsMachine() async throws {
        let recorder = recorder()
        await serve(recorder, call(10))
        log.appendLine(Data("not a record".utf8), to: file)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { log.reads == 1 }
        await serve(recorder, call(11))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { lines.contains { $0.type == .missed } }
        try logs("kept.example")
        log.appendLine(Data("{}".utf8), to: file)
        await recorder.sessionEnded(Self.session)
        #expect(try copied == ["kept.example"])
        #expect(copies.map(\.skipped) == [1])
        #expect(
            lines.first { $0.type == .missed }?.reason == "a line of the machine's egress log is no egress record of it"
        )
    }

    // Low room writes one missed line and leaves the lines in the machine's log for the next copy.
    @Test func waitsForRoomWithTheLinesItHasNotCopied() async throws {
        let recorder = recorder()
        await serve(recorder, call(10))
        store.setRoom(1 << 20)
        try logs("a.example")
        await serve(recorder, call(11))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { lines.contains { $0.type == .missed } }
        try logs("b.example")
        await serve(recorder, call(12))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { log.reads == 3 }
        store.setRoom(1 << 40)
        await recorder.sessionEnded(Self.session)
        #expect(try copied == ["a.example", "b.example"])
        #expect(lines.filter { $0.type == .missed }.map(\.what) == ["egress"])
    }

    @Test func stopsAfterAWriteThatFailed() async throws {
        let recorder = recorder()
        await serve(recorder, call(10))
        store.fail("the disk is gone", files: RecordingFiles.egress)
        try logs("a.example")
        await serve(recorder, call(11))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { lines.contains { $0.type == .missed } }
        store.fail(nil)
        try logs("b.example")
        await recorder.sessionEnded(Self.session)
        #expect(try copied.isEmpty && copies.isEmpty)
        #expect(lines.filter { $0.type == .missed }.map(\.reason) == ["the disk is gone"])
    }

    // A crash between a copy and its index line leaves more in the file than the index says.
    @Test func measuresTheEgressLogOfARecordingACrashLeftOpen() async throws {
        let id = RecordingID()
        let open = try RecordingIndexLine.open(at: clock.now, seq: 3, by: Self.actor, machine: Self.machine).line
        let copy = try RecordingIndexLine.egress(at: clock.now, seq: 3, first: 1, lines: 1, bytes: 4, sha256: "01")
            .line
        let data = Data("one\ntwo\n".utf8)
        store.seed(
            id, machine: Self.machine.id, files: [RecordingFiles.index: open + copy, RecordingFiles.egress: data])
        await recorder().start()
        let index = store.lines(of: id)
        #expect(index.suffix(2).map(\.type) == [.egress, .close])
        let measured = try #require(index.dropLast().last)
        #expect(measured.bytes == 8 && measured.sha256 == AuditDigest.sha256Hex(data) && measured.lines == nil)
        #expect(RecordingFiles.egressLog(in: index)?.sha256 == AuditDigest.sha256Hex(data))
        #expect(index.last?.files == 1)
    }

    @Test func keepsNoEgressLogWithoutTheMachinesLogs() async throws {
        let recorder = SessionRecorder(store: store, source: source, audit: audit, now: { [clock] in clock.now })
        await serve(recorder, call(10))
        try logs("a.example")
        await recorder.sessionEnded(Self.session)
        #expect(copies.isEmpty && log.reads == 0)
    }
}
