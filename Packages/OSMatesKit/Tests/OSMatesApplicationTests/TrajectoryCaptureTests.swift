import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0203: a recording as an entry, its timed inputs as events of their steps.
@Suite(.timeLimit(.minutes(1))) struct TrajectoryCaptureTests {
    let auditStore = FakeAuditStore()
    let store = FakeRecordingStore()
    let source = FakeRecordingSource()
    let files = FakeHostFileSystem()
    let clock = TestClock()
    let trail: AuditTrail
    let recorder: SessionRecorder

    static let session = AgentSessionID.process(
        MachineOwner(processIdentifier: 500, startedAt: Date(timeIntervalSince1970: 1)))
    static let actor = AuditActor(kind: .agent, session: "500@1", client: "agent.sh", clientKind: "team")
    static let machine = RecordedMachine(
        id: VirtualMachineID(), name: "traj-1234abcd-1", system: .linux, engine: .virtualization, width: 1280,
        height: 800, setting: .trajectory)
    static let video = Data("hevc in mp4".utf8)

    init() {
        let clock = clock
        trail = AuditTrail(
            store: auditStore, heads: FakeAuditHeads(),
            identity: AuditTrail.Identity(build: "b", version: "1", processIdentifier: 1, account: "dat"),
            now: { clock.now })
        recorder = SessionRecorder(store: store, source: source, audit: trail, now: { clock.now })
        source.add(Self.machine)
    }

    var capture: TrajectoryCapture {
        let trail = trail
        return TrajectoryCapture(
            recordings: RecordingReader(store: store),
            audit: AuditReader(store: auditStore, heads: FakeAuditHeads(), snapshot: { await trail.snapshot() }),
            files: files)
    }

    func request(_ tool: String, _ id: String, _ op: String) async throws -> UInt64 {
        let machine = AuditMachine(name: Self.machine.name)
        let ticket = try #require(
            try await trail.begin(
                AuditCall(op: op, machine: machine), by: Self.actor, tool: AuditToolCall(name: tool, call: id)))
        let seq = try #require(ticket.seq)
        await recorder.willServe(
            RecordedCall(
                session: Self.session, actor: Self.actor, machine: machine, seq: seq,
                tool: AuditToolCall(name: tool, call: id), op: op))
        await recorder.served(seq, .ok)
        await trail.end(ticket, .ok, detail: [:])
        return seq
    }

    func eventually(_ condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(try condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try condition())
    }

    // A recorded session whose video timed one click and one typed line, with its files where the Mac keeps them.
    func recorded() async throws -> (RecordingID, [UInt64]) {
        await trail.open()
        let click = try await request("input_actions", "1", "perform")
        let id = try #require(store.ids.first)
        try await eventually { store.lines(of: id).contains { $0.type == .video } }
        store.seed(id, machine: Self.machine.id, files: [RecordingFiles.video(1): Self.video])
        let typed = try await request("type_text", "2", "perform")
        var press = TrajectoryInput(action: .type)
        press.text = "hello"
        var point = TrajectoryInput(action: .click)
        (point.x, point.y, point.button, point.count) = (640, 400, .right, 1)
        source.endVideos(
            with: VideoSummary(
                bytes: UInt64(Self.video.count), frames: 9, duration: 3, width: 1280, height: 800, end: .closed,
                began: "2027-01-15T08:00:00.000Z",
                inputs: [
                    TimedInput(seq: click, input: point, start: 0.5, end: 0.52, time: "2027-01-15T08:00:00.500Z"),
                    TimedInput(seq: typed, input: press, start: 1.25, end: 1.6, time: "2027-01-15T08:00:01.250Z"),
                ]))
        await recorder.sessionEnded(Self.session)
        let folder = store.folder(of: id, machine: Self.machine.id)
        for name in store.files(of: id) {
            files[file: folder.appending(path: name).path(percentEncoded: false)] = try #require(
                store.data(name, of: id))
        }
        return (id, [click, typed])
    }

    @Test func writesTheEntryWithItsTaskEventsAndFiles() async throws {
        let (id, seqs) = try await recorded()
        let task = TrajectoryTask(id: "open-menu", instruction: "Open the desktop menu.", machine: "ubuntu")
        let entry = try await capture.write(
            id, as: TrajectoryEntryDraft(id: "open-menu-1", task: task, outcome: .judged(by: .check, exitCode: 0)),
            to: "/runs/one/traj-1234abcd-1")

        let read = try TrajectoryEntry.parse(try #require(files[file: "/runs/one/traj-1234abcd-1/entry.json"]))
        #expect(read == entry)
        #expect(entry.task == task && entry.outcome.score == 1 && entry.recording == id)
        #expect(entry.eventCount == 2 && entry.session == "500@1" && entry.machine == Self.machine)
        #expect(
            entry.videos == [
                TrajectoryEntryVideo(
                    file: "video/video-1.mp4", began: "2027-01-15T08:00:00.000Z", duration: .milliseconds(3000),
                    frames: 9,
                    width: 1280, height: 800)
            ])
        let paths = entry.files.map(\.path)
        #expect(
            paths.contains("trajectory.json") && paths.contains("events.jsonl") && paths.contains("video/video-1.mp4"))
        #expect(!paths.contains { $0.hasPrefix("inputs/") }, "events.jsonl holds them")
        for file in entry.files {
            let data = try #require(files[file: "/runs/one/traj-1234abcd-1/" + file.path], "\(file.path)")
            #expect(AuditDigest.sha256Hex(data) == file.sha256 && UInt64(data.count) == file.bytes, "\(file.path)")
        }

        let json = try #require(files[file: "/runs/one/traj-1234abcd-1/trajectory.json"])
        let document = try JSONDecoder().decode(TrajectoryDocument.self, from: json)
        #expect(document.steps[1].source == .user && document.steps[1].message == task.instruction)
        #expect(document.extra?.osmates.inputs == nil)
        #expect(!String(decoding: json, as: UTF8.self).contains("inputs/"), "the entry has no inputs folder")
        let agentSteps = document.steps.filter { $0.source == .agent }
        #expect(
            agentSteps.map { $0.extra?.osmates.events } == [
                [TrajectoryLines(first: 1, last: 1)], [TrajectoryLines(first: 2, last: 2)],
            ])
        let events = try String(
            decoding: try #require(files[file: "/runs/one/traj-1234abcd-1/events.jsonl"]), as: UTF8.self
        )
        .split(separator: "\n").map { try JSONDecoder().decode(TrajectoryEvent.self, from: Data($0.utf8)) }
        #expect(events.map(\.seq) == seqs)
        #expect(events.map(\.step) == agentSteps.map(\.stepID))
        #expect(events.map(\.video) == ["video/video-1.mp4", "video/video-1.mp4"])
        #expect(events[1].input.text == "hello" && events[0].input.button == .right)
        #expect(events[0].start == 0.5)
    }

    @Test func keepsTheAgentsOutputAlreadyInTheFolder() async throws {
        let (id, _) = try await recorded()
        files[file: "/runs/one/traj-1/agent/stdout.txt"] = Data("thinking\n".utf8)
        files[file: "/runs/one/traj-1/agent/stderr.txt"] = Data()
        let entry = try await capture.write(
            id,
            as: TrajectoryEntryDraft(
                id: "t-1", task: TrajectoryTask(id: "t", instruction: "Do it."),
                outcome: TrajectoryOutcome(result: .failed),
                agent: TrajectoryAgentRun(command: ["./agent.sh"], exitCode: 1),
                files: [TrajectoryPaths.agentOutput, TrajectoryPaths.agentErrors]),
            to: "/runs/one/traj-1")
        let output = try #require(entry.files.first { $0.path == TrajectoryPaths.agentOutput })
        #expect(output.sha256 == AuditDigest.sha256Hex(Data("thinking\n".utf8)) && output.bytes == 9)
        #expect(entry.agent?.exitCode == 1 && entry.outcome.score == 0)

        files[file: "/runs/one/other/kept.txt"] = Data("x".utf8)
        await #expect(throws: ServiceError.self) {
            _ = try await capture.write(
                id,
                as: TrajectoryEntryDraft(
                    id: "t-2", task: TrajectoryTask(id: "t", instruction: "Do it."),
                    outcome: TrajectoryOutcome(result: .failed)),
                to: "/runs/one/other")
        }
    }

    @Test func namesInputsThatDifferFromTheIndex() async throws {
        let (id, _) = try await recorded()
        let folder = store.folder(of: id, machine: Self.machine.id)
        files[file: folder.appending(path: "inputs-1.jsonl").path(percentEncoded: false)] = Data("{}\n".utf8)
        let entry = try await capture.write(
            id,
            as: TrajectoryEntryDraft(
                id: "t-1", task: TrajectoryTask(id: "t", instruction: "Do it."),
                outcome: TrajectoryOutcome(result: .passed)),
            to: "/out")
        #expect(entry.eventCount == 0)
        #expect(entry.problems.contains { $0.contains("inputs/inputs-1.jsonl differs from the recording's index") })
    }

    @Test func asksThePersonForPro() async throws {
        let (id, _) = try await recorded()
        let draft = TrajectoryEntryDraft(
            id: "t-1", task: TrajectoryTask(id: "t", instruction: "Do it."), outcome: TrajectoryOutcome(result: .passed)
        )
        await #expect(throws: ServiceError.editionRequired(.trajectories, .free(.account))) {
            _ = try await capture.capture(id, as: draft, to: "/free", editions: FakeEditionSource(.free(.account)))
        }
        #expect(try files.contents(of: "/free").isEmpty)
        let entry = try await capture.capture(id, as: draft, to: "/pro", editions: FakeEditionSource(.pro()))
        #expect(files[file: "/pro/entry.json"] != nil && entry.id == "t-1")
    }
}
