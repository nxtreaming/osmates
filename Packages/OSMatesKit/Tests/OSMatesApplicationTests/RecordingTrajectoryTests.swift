import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A recording's trajectory from pages of its index and of the trail, checked against the trail's close record
// (ADR-0101 points 10 and 15).
@Suite(.timeLimit(.minutes(1))) struct RecordingTrajectoryTests {
    let auditStore = FakeAuditStore()
    let store = FakeRecordingStore()
    let source = FakeRecordingSource()
    let clock = TestClock()
    let trail: AuditTrail
    let recorder: SessionRecorder

    static let session = AgentSessionID.process(
        MachineOwner(processIdentifier: 500, startedAt: Date(timeIntervalSince1970: 1)))
    static let actor = AuditActor(kind: .agent, session: "500@1", client: "claude-code", clientKind: "team")
    static let machine = RecordedMachine(
        id: VirtualMachineID(), name: "dev", system: .linux, engine: .virtualization, width: 1280, height: 800,
        setting: .on)

    init() {
        let clock = clock
        trail = AuditTrail(
            store: auditStore, heads: FakeAuditHeads(),
            identity: AuditTrail.Identity(build: "b", version: "1", processIdentifier: 1, account: "dat"),
            now: { clock.now })
        recorder = SessionRecorder(store: store, source: source, audit: trail, now: { clock.now })
        source.add(Self.machine)
    }

    var trajectory: RecordingTrajectory {
        let trail = trail
        return RecordingTrajectory(
            recordings: RecordingReader(store: store),
            audit: AuditReader(store: auditStore, heads: FakeAuditHeads(), snapshot: { await trail.snapshot() }))
    }

    // A request as the router records and serves it.
    @discardableResult
    func request(
        _ tool: String, _ id: String, _ op: String, startsJob: Bool = false, pointer: [RecordedPointer] = [],
        reply: RecordedReply = .ok, session: AgentSessionID = session, machine: AuditMachine = AuditMachine(name: "dev")
    ) async throws -> AuditTicket {
        let actor = AuditActor(
            kind: .agent, session: session.description, client: "claude-code", clientKind: "team")
        let ticket = try #require(
            try await trail.begin(
                AuditCall(op: op, machine: machine, startsJob: startsJob), by: actor,
                tool: AuditToolCall(name: tool, call: id)))
        let seq = try #require(ticket.seq)
        await recorder.willServe(
            RecordedCall(
                session: session, actor: actor, machine: machine, seq: seq,
                tool: AuditToolCall(name: tool, call: id), op: op, startsJob: startsJob,
                program: startsJob ? "/bin/sh" : nil, pointer: pointer))
        await recorder.served(seq, reply)
        await trail.end(ticket, .ok, detail: [:])
        return ticket
    }

    var id: RecordingID {
        get throws { try #require(store.ids.first) }
    }

    @Test func pagesTheIndexAndTheTrail() async throws {
        await trail.open()
        let pointer = [RecordedPointer(action: .move, x: 1, y: 1)]
        for call in 1...1100 {
            try await request("input_actions", "\(call)", "perform", pointer: pointer)
        }
        await recorder.sessionEnded(Self.session)
        let export = try await trajectory.build(try id, paths: .relative)
        #expect(export.problems.isEmpty, "\(export.problems)")
        let steps = export.document.steps.filter { $0.source == .agent }
        #expect(steps.count == 1100 && steps.last?.toolCalls?.first?.toolCallID == "1100")
        #expect(steps.allSatisfy { $0.extra?.osmates.pointer == pointer })
        #expect(!export.isOpen && export.machine == Self.machine)
    }

    @Test func findsResultsAndJobEndsByRef() async throws {
        await trail.open()
        let shot = Screenshot(
            png: Data([1, 2, 3]), width: 1280, height: 800,
            frame: FrameID(epoch: DisplayEpoch(rawValue: 0x5e0c_9b21), number: 4))
        try await request("screen_capture", "1", "screenshot", reply: .screenshot(shot))
        let ticket = try await request("vm_exec", "2", "exec", startsJob: true)
        let job = JobID()
        await recorder.output(ticket, job: job, .standardOutput, Data("out\n".utf8))
        let status = JobStatus(
            id: job, kind: .execute, summary: "", machine: "dev", state: .succeeded,
            result: .process(GuestProcessState(isRunning: false, exitCode: 3)), output: [.standardOutput: 4])
        await trail.jobEnded(status, ticket: ticket)
        await recorder.jobEnded(ticket, status)
        await recorder.sessionEnded(Self.session)
        let export = try await trajectory.build(try id, paths: .relative)
        #expect(export.problems.isEmpty, "\(export.problems)")
        let exec = try #require(export.document.steps.first { $0.toolCalls?.first?.functionName == "vm_exec" })
        #expect(exec.observation?.results.first?.content.first?.text?.contains("exit 3, 4 bytes of output") == true)
        #expect(exec.extra?.osmates.casts == ["casts/\(job).cast"])
        let cast = try #require(export.files.first { $0.name.hasPrefix("casts/") })
        let data = try #require(store.data("exec/\(job).cast", of: try id))
        #expect(cast.name == "casts/\(job).cast" && cast.sha256 == AuditDigest.sha256Hex(data))
        let screen = try #require(export.files.first { $0.name.hasPrefix("images/") })
        #expect(screen.name == "images/\(AuditDigest.sha256Hex(shot.png)).png")
        #expect(screen.file == "screens/\(screen.sha256 ?? "").png")
        #expect(export.folder == store.folder(of: try id, machine: Self.machine.id))
    }

    // A call osmatesd's exit cut has no result in the trail: a note, not a problem of the recording's anchor.
    @Test func keepsACallWithoutAResultApartFromProblems() async throws {
        await trail.open()
        try await request("vm_info", "1", "info")
        let machine = AuditMachine(name: "dev")
        let tool = AuditToolCall(name: "vm_exec", call: "2")
        let ticket = try #require(
            try await trail.begin(AuditCall(op: "exec", machine: machine, startsJob: true), by: Self.actor, tool: tool))
        let seq = try #require(ticket.seq)
        await recorder.willServe(
            RecordedCall(
                session: Self.session, actor: Self.actor, machine: machine, seq: seq, tool: tool, op: "exec",
                startsJob: true, program: "/bin/sh"))
        await recorder.closeAll(.osmatesdExit)
        let export = try await trajectory.build(try id, paths: .relative)
        #expect(export.problems.isEmpty, "\(export.problems)")
        #expect(export.notes == ["Call \(seq) (vm_exec #2) has no result in the trail."])
        #expect(export.document.extra?.osmates.problems == export.notes)
    }

    @Test func namesAnIndexThatDiffersFromTheTrail() async throws {
        await trail.open()
        try await request("vm_info", "1", "info")
        await recorder.sessionEnded(Self.session)
        let id = try self.id
        let index = try #require(store.data(RecordingFiles.index, of: id))
        store.setData(
            Data(String(decoding: index, as: UTF8.self).replacing("500@1", with: "501@1").utf8),
            of: RecordingFiles.index, of: id)
        let export = try await trajectory.build(id, paths: .relative)
        #expect(export.problems.contains { $0.hasPrefix("The index differs from the trail") }, "\(export.problems)")
    }

    @Test func namesARecordingWithoutItsCloseRecord() async throws {
        await trail.open()
        let id = RecordingID()
        let date = Date.now
        let index =
            try RecordingIndexLine.open(at: date, seq: 1, by: Self.actor, machine: Self.machine).line
            + RecordingIndexLine.close(at: date, reason: .sessionEnded, calls: 0, files: 0, bytes: 0).line
        store.seed(id, machine: Self.machine.id, files: [RecordingFiles.index: index])
        let export = try await trajectory.build(id, paths: .relative)
        #expect(export.problems.contains("The trail has no record of the recording's close."), "\(export.problems)")
    }

    // A video's file is copied with the SHA-256 of its end, one still written without one, and one that got no frame
    // is no file (ADR-0101 point 13).
    @Test func exportsTheVideosThatHaveAFile() async throws {
        await trail.open()
        let id = RecordingID()
        let date = Date.now
        let none = VideoSummary(bytes: 0, frames: 0, duration: 0, width: 1280, height: 800, end: .closed)
        var index = try RecordingIndexLine.open(at: date, seq: 1, by: Self.actor, machine: Self.machine).line
        for line in [
            RecordingIndexLine.video(at: date, file: "video-1.mp4"),
            .videoEnd(at: date, file: "video-1.mp4", end: .closed, summary: nil, bytes: 9, sha256: "01"),
            .video(at: date, file: "video-2.mp4"),
            .videoEnd(at: date, file: "video-2.mp4", end: .closed, summary: none, bytes: nil, sha256: nil),
            .video(at: date, file: "video-3.mp4"),
        ] {
            index += try line.line
        }
        store.seed(id, machine: Self.machine.id, files: [RecordingFiles.index: index])
        let export = try await trajectory.build(id, paths: .relative)
        #expect(
            export.files == [
                RecordingFile(file: "video-1.mp4", name: "video/video-1.mp4", sha256: "01"),
                RecordingFile(file: "video-3.mp4", name: "video/video-3.mp4", sha256: nil),
            ])
    }

    // The export copies egress.jsonl against its last copy's SHA-256, and each step names its lines (ADR-0101 point 17).
    @Test func exportsTheEgressLogAndEachStepsLines() async throws {
        await trail.open()
        let log = FakeEgressLog()
        let folder = URL(filePath: "/Egress", directoryHint: .isDirectory)
        let file = EgressLogs.file(of: Self.machine.id, in: folder)
        var machine = Self.machine
        machine.egress = .allowlist
        source.add(machine)
        let clock = clock
        let recorder = SessionRecorder(
            store: store, source: source, audit: trail, egress: (log, folder), now: { clock.now })
        let record = { (name: String) in
            EgressRecord.dns(name, type: "A", decision: .allowed, reason: .rule, machine: machine.id, at: clock.now)
        }
        let actor = AuditActor(kind: .agent, session: "500@1", client: "claude-code", clientKind: "team")
        for (number, (call, name)) in [("1", "a.example"), ("2", "b.example")].enumerated() {
            let ticket = try #require(
                try await trail.begin(
                    AuditCall(op: "info", machine: AuditMachine(name: "dev")), by: actor,
                    tool: AuditToolCall(name: "vm_info", call: call)))
            let seq = try #require(ticket.seq)
            await recorder.willServe(
                RecordedCall(
                    session: Self.session, actor: actor, machine: AuditMachine(name: "dev"), seq: seq,
                    tool: AuditToolCall(name: "vm_info", call: call), op: "info"))
            try log.append([record(name)], to: file)
            await recorder.served(seq, .ok)
            await trail.end(ticket, .ok, detail: [:])
            // Each copy runs off the request's way; the next call's line waits for it.
            let deadline = ContinuousClock.now + .seconds(10)
            while store.lines(of: try id).filter({ $0.type == .egress }).count <= number,
                ContinuousClock.now < deadline
            {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        await recorder.sessionEnded(Self.session)
        let export = try await trajectory.build(try id, paths: .relative)
        let data = try #require(store.data(RecordingFiles.egress, of: try id))
        #expect(
            export.files == [
                RecordingFile(file: "egress.jsonl", name: "egress.jsonl", sha256: AuditDigest.sha256Hex(data))
            ])
        let lines = export.document.steps.filter { $0.source == .agent }.flatMap { $0.extra?.osmates.egress ?? [] }
        #expect(lines == [TrajectoryLines(first: 1, last: 1), TrajectoryLines(first: 2, last: 2)])
        #expect(
            export.document.extra?.osmates.egress == TrajectoryEgress(logging: .traffic, file: "egress.jsonl", lines: 2)
        )
        #expect(export.problems.isEmpty, "\(export.problems)")
    }

    // An index line naming a file no recording makes reaches neither the export's files nor its document
    // (ADR-0101 point 16).
    @Test func leavesOutFilesNoRecordingMakes() async throws {
        await trail.open()
        let id = RecordingID()
        let date = Date.now
        let png = Data("png".utf8)
        let shot = Screenshot(
            png: png, width: 1, height: 1, frame: FrameID(epoch: DisplayEpoch(rawValue: 1), number: 1))
        var index = try RecordingIndexLine.open(at: date, seq: 1, by: Self.actor, machine: Self.machine).line
        for (seq, file) in [(2, "screens/../../outside.png"), (3, "screens/x.png")] {
            index += try RecordingIndexLine.screen(
                at: date, seq: UInt64(seq), cause: .agent, screenshot: shot, file: file,
                sha256: AuditDigest.sha256Hex(png)
            ).line
        }
        store.seed(id, machine: Self.machine.id, files: [RecordingFiles.index: index])
        let export = try await trajectory.build(id, paths: .relative)
        #expect(export.files.isEmpty)
        #expect(export.index.allSatisfy { $0.file == nil })
        let document = String(decoding: try JSONEncoder().encode(export.document), as: UTF8.self)
        #expect(!document.contains("images/"), "\(document)")
        for (line, file) in [(2, "screens/../../outside.png"), (3, "screens/x.png")] {
            #expect(
                export.problems.contains(
                    "Line \(line) of the index names \(file), which is not a file of a recording, so it is left out."),
                "\(export.problems)")
        }
    }

    @Test func buildsAnOpenRecordingWithThatProblem() async throws {
        await trail.open()
        try await request("vm_info", "1", "info")
        let export = try await trajectory.build(try id, paths: .absolute)
        #expect(export.isOpen && export.document.steps.count == 2)
        #expect(export.problems.contains { $0.hasPrefix("The recording is open") }, "\(export.problems)")
        #expect(export.document.extra?.osmates.problems == export.problems)
    }

    // MARK: - The recording's span of the trail (ADR-0107 point 11)

    var reader: AuditReader {
        let trail = trail
        return AuditReader(store: auditStore, heads: FakeAuditHeads(), snapshot: { await trail.snapshot() })
    }

    func person(_ op: String, on machine: String) async throws {
        let ticket = try await trail.begin(
            AuditCall(op: op, machine: AuditMachine(name: machine)), by: AuditActor(kind: .cli, session: "600@1"),
            tool: nil)
        await trail.end(ticket, .ok, detail: [:])
    }

    // A day's file before the session, the session's file, and a file a day after its close.
    @Test func readsOnlyTheRecordingsSpan() async throws {
        await trail.open()
        try await person("info", on: "dev")
        clock.advance(minutes: 24 * 60)
        try await person("info", on: "other")
        clock.advance(minutes: 2)
        let session = AgentSessionID.process(MachineOwner(processIdentifier: 501, startedAt: clock.now))
        await trail.session(
            AuditActor(kind: .agent, session: session.description, client: "claude-code"), opened: true,
            detail: ["signer": "Developer ID Application: Anthropic PBC (Q6L2SF6YDW)"])
        try await request("vm_info", "1", "info", session: session)
        try await request("screen_capture", "2", "screenshot", session: session)
        await recorder.sessionEnded(session)
        clock.advance(minutes: 24 * 60)
        try await person("info", on: "dev")
        let names = auditStore.names
        try #require(names.count == 3)
        auditStore.resetReads()
        let export = try await trajectory.build(try id, paths: .relative)
        #expect(export.problems.isEmpty, "\(export.problems)")
        #expect(export.document.steps.filter { $0.source == .agent }.count == 2)
        #expect(export.document.agent.extra?.osmates.signer == "Developer ID Application: Anthropic PBC (Q6L2SF6YDW)")
        #expect(auditStore.bytesRead[names[0]] == nil && auditStore.bytesRead[names[2]] == nil)
        #expect(auditStore.listings == 0)
    }

    @Test func keepsTheSessionTheMachineAndWhatRefersToThem() async throws {
        await trail.open()
        try await request("vm_info", "1", "info")
        try await request("vm_info", "2", "info", machine: AuditMachine(name: "other"))
        try await person("info", on: "other")
        let ticket = try await request("vm_exec", "3", "exec", startsJob: true)
        let status = JobStatus(
            id: JobID(), kind: .execute, summary: "", machine: "dev", state: .succeeded,
            result: .process(GuestProcessState(isRunning: false, exitCode: 0)))
        await trail.jobEnded(status, ticket: ticket)
        await recorder.sessionEnded(Self.session)
        let export = try await trajectory.build(try id, paths: .relative)
        let calls = export.document.steps.compactMap { $0.toolCalls?.first?.toolCallID }
        #expect(calls == ["1", "3"])
        let exec = try #require(export.document.steps.first { $0.toolCalls?.first?.toolCallID == "3" })
        #expect(exec.observation?.results.first?.content.first?.text?.contains("exit 0") == true)
    }

    @Test func findsTheSessionsOpenNewestFirst() async throws {
        await trail.open()
        let session = AgentSessionID.process(MachineOwner(processIdentifier: 502, startedAt: clock.now))
        await trail.session(
            AuditActor(kind: .agent, session: session.description, client: "claude-code"), opened: true,
            detail: ["reportedName": "Claude Code"])
        for call in 0..<5 {
            try await person("info", on: "dev\(call)")
        }
        clock.advance(minutes: 1)
        try await request("vm_info", "1", "info", session: session)
        await recorder.sessionEnded(session)
        let export = try await trajectory.build(try id, paths: .relative)
        #expect(export.document.agent.extra?.osmates.reportedName == "Claude Code")
        #expect(export.document.sessionID == session.description)
    }

    // A lease that starts with no call in flight opens a recording whose open line has no seq.
    func leaseOpened() async throws {
        await trail.open()
        try await person("info", on: "dev")
        let lease = MachineLease(
            machine: Self.machine.id,
            holder: LeaseHolder(session: Self.session, clientKey: "k", name: "claude-code", displayName: "claude-code"),
            acquiredAt: clock.now)
        await recorder.leaseStarted(lease, screen: false)
        clock.advance(minutes: 1)
        try await request("vm_info", "1", "info")
        await recorder.sessionEnded(Self.session)
        let index = try #require(store.data(RecordingFiles.index, of: try id))
        let open = try RecordingIndexLine.parse(try #require(AuditLine.lines(of: index).lines.first))
        try #require(open.type == .open && open.seq == nil)
    }

    @Test func findsALeasesOpenRecordBelowItsFirstCall() async throws {
        try await leaseOpened()
        let export = try await trajectory.build(try id, paths: .relative)
        #expect(export.problems.isEmpty, "\(export.problems)")
        #expect(export.document.steps.compactMap { $0.toolCalls?.first?.toolCallID } == ["1"])
    }

    @Test func buildsALeasesRecordingWhoseOpenRecordIsGone() async throws {
        try await leaseOpened()
        let file = try #require(auditStore.names.first)
        let lines = AuditLine.lines(of: auditStore.files[file]?.data ?? Data()).lines.filter { line in
            (try? AuditLine.parse(line).get().record.op) != "recordingOpened"
        }
        auditStore.setData(lines.reduce(Data()) { $0 + $1 + Data([0x0A]) }, of: file)
        let export = try await trajectory.build(try id, paths: .relative)
        #expect(export.problems.contains { $0.hasPrefix("The trail has no record of the recording's open") })
        #expect(export.document.steps.compactMap { $0.toolCalls?.first?.toolCallID } == ["1"])
    }

    @Test func anOpenRecordingReadsToTheEnd() async throws {
        await trail.open()
        try await request("vm_info", "1", "info")
        clock.advance(minutes: 23 * 60)
        try await request("vm_info", "2", "info")
        try #require(auditStore.names.count == 2)
        let export = try await trajectory.build(try id, paths: .relative)
        #expect(export.isOpen)
        #expect(export.document.steps.compactMap { $0.toolCalls?.first?.toolCallID } == ["1", "2"])
    }
}
