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
    let trail: AuditTrail
    let recorder: SessionRecorder

    static let session = MachineOwner(processIdentifier: 500, startedAt: Date(timeIntervalSince1970: 1))
    static let actor = AuditActor(kind: .agent, session: "500@1", client: "claude-code", clientKind: "team")
    static let machine = RecordedMachine(
        id: VirtualMachineID(), name: "dev", system: .linux, engine: .virtualization, width: 1280, height: 800,
        setting: .on)

    init() {
        trail = AuditTrail(
            store: auditStore, heads: FakeAuditHeads(),
            identity: AuditTrail.Identity(build: "b", version: "1", processIdentifier: 1, account: "dat"))
        recorder = SessionRecorder(store: store, source: source, audit: trail)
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
        reply: RecordedReply = .ok
    ) async throws -> AuditTicket {
        let machine = AuditMachine(name: "dev")
        let ticket = try #require(
            try await trail.begin(
                AuditCall(op: op, machine: machine, startsJob: startsJob), by: Self.actor,
                tool: AuditToolCall(name: tool, call: id)))
        let seq = try #require(ticket.seq)
        await recorder.willServe(
            RecordedCall(
                session: Self.session, actor: Self.actor, machine: machine, seq: seq,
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

    @Test func buildsAnOpenRecordingWithThatProblem() async throws {
        await trail.open()
        try await request("vm_info", "1", "info")
        let export = try await trajectory.build(try id, paths: .absolute)
        #expect(export.isOpen && export.document.steps.count == 2)
        #expect(export.problems.contains { $0.hasPrefix("The recording is open") }, "\(export.problems)")
        #expect(export.document.extra?.osmates.problems == export.problems)
    }
}
