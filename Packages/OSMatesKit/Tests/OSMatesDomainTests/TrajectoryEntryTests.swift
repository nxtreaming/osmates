import Foundation
import OSMatesDomain
import Testing

// ADR-0203: the entry format, its inputs on the video's timeline, the steps they belong to, and the limits of a run.
@Suite struct TrajectoryEntryTests {
    static let began = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func keepsEveryActionWithItsKeysTextAndPoints() throws {
        let click = try #require(
            TrajectoryInput(
                action: .click(at: DisplayPoint(x: 10, y: 20), button: .left, count: 2, modifiers: [.shift])))
        #expect(click.action == .click)
        #expect((click.x, click.y) == (10, 20))
        #expect(click.count == 2)
        #expect(click.modifiers == [.shift])
        let typed = try #require(TrajectoryInput(action: .type("hello\n")))
        #expect(typed.text == "hello\n")
        let pasted = try #require(TrajectoryInput(action: .paste("secret")))
        #expect(pasted.action == .paste)
        #expect(pasted.text == "secret")
        let press = try #require(TrajectoryInput(action: .press(Keystroke(.c, modifiers: [.control, .shift]))))
        #expect(press.key == .c)
        #expect(press.modifiers == [.control, .shift])
        let drag = try #require(
            TrajectoryInput(
                action: .drag(
                    path: [DisplayPoint(x: 1, y: 2), DisplayPoint(x: 3, y: 4), DisplayPoint(x: 5, y: 6)],
                    button: .left, modifiers: [])))
        #expect(drag.path == [[1, 2], [3, 4], [5, 6]])
        #expect(drag.modifiers == nil)
        let scroll = try #require(
            TrajectoryInput(action: .scroll(at: DisplayPoint(x: 7, y: 8), deltaX: 0, deltaY: 3, modifiers: [])))
        #expect(scroll.deltaY == 3)
        #expect(TrajectoryInput(action: .keystrokes([KeystrokeRun(keys: [.a])])) == nil)
        #expect(TrajectoryInput(action: .drag(path: [], button: .left, modifiers: [])) == nil)
    }

    @Test func timesInputsFromTheVideosFirstFrame() throws {
        let input = TrajectoryInput(action: .move)
        let marks = [
            VideoTimeline.Mark(input: input, seq: 4, start: .milliseconds(1_734), end: .milliseconds(1_801)),
            VideoTimeline.Mark(input: input, seq: 5, start: .milliseconds(150), end: .milliseconds(160)),
        ]
        let timed = VideoTimeline.timed(marks, first: .milliseconds(200), began: Self.began)
        #expect(timed.map(\.start) == [1.534, -0.05])
        #expect(timed.map(\.end) == [1.601, -0.04])
        #expect(timed.map(\.seq) == [4, 5])
        #expect(timed[0].time == AuditRecord.time(Self.began.addingTimeInterval(1.734)))
        #expect(
            VideoTimeline.firstFrame(began: Self.began, first: .milliseconds(200))
                == AuditRecord.time(Self.began.addingTimeInterval(0.2)))
        // Without a frame there is no movie, so nothing to time the inputs on.
        #expect(VideoTimeline.timed(marks, first: nil, began: Self.began).isEmpty)
        #expect(VideoTimeline.firstFrame(began: Self.began, first: nil) == nil)
    }

    // A mark and the frames share one clock, so the only error left is the rounding to the millisecond.
    @Test func linesUpWithTheFramesWithinAMillisecond() {
        let first = Duration.nanoseconds(123_456_789)
        for offset in stride(from: Int64(0), to: 50_000_000_000, by: 7_777_777_777) {
            let mark = first + .nanoseconds(offset)
            let timed = VideoTimeline.timed(
                [VideoTimeline.Mark(input: TrajectoryInput(action: .move), seq: nil, start: mark, end: mark)],
                first: first, began: Self.began)
            let exact = Double(offset) / 1_000_000_000
            #expect(abs(timed[0].start - exact) <= 0.0005)
        }
    }

    func document() -> TrajectoryDocument {
        func agent(_ id: Int, _ call: String, seqs: [UInt64]) -> TrajectoryStep {
            var extra = TrajectoryStepExtra()
            extra.requests = seqs.map { TrajectoryRequest(op: "perform", seq: $0, detail: [:], outcome: nil) }
            return TrajectoryStep(
                stepID: id, timestamp: "2027-01-15T08:00:0\(id).000Z", source: .agent, message: "",
                toolCalls: [TrajectoryToolCall(toolCallID: call, functionName: "input_actions")],
                extra: TrajectoryExtra(extra))
        }
        return TrajectoryDocument(
            sessionID: "500@1", agent: TrajectoryAgent(name: "agent", version: "unknown"),
            steps: [
                TrajectoryStep(stepID: 1, timestamp: "2027-01-15T08:00:00.000Z", source: .system, message: "opened"),
                agent(2, "1", seqs: [10, 11]), agent(3, "2", seqs: [12]),
                TrajectoryStep(stepID: 4, timestamp: "2027-01-15T08:00:04.000Z", source: .system, message: "ended"),
            ])
    }

    func timed(_ seq: UInt64?, at seconds: Double, wall: String) -> TimedInput {
        TimedInput(seq: seq, input: TrajectoryInput(action: .move), start: seconds, end: seconds + 0.01, time: wall)
    }

    @Test func putsTheTaskAfterTheOpeningAndEachInputInItsStep() throws {
        let task = TrajectoryTask(id: "t1", instruction: "Open Files.", machine: "ubuntu")
        let built = TrajectoryEntryBuilder.build(
            document(), task: task,
            inputs: [
                (
                    "video/video-2.mp4",
                    [timed(12, at: 0.5, wall: "2027-01-15T08:00:03.500Z")]
                ),
                (
                    "video/video-1.mp4",
                    [
                        timed(10, at: 1.0, wall: "2027-01-15T08:00:01.000Z"),
                        timed(11, at: 1.2, wall: "2027-01-15T08:00:01.200Z"),
                        timed(99, at: 1.4, wall: "2027-01-15T08:00:01.400Z"),
                    ]
                ),
            ])
        let steps = built.document.steps
        #expect(steps.map(\.stepID) == [1, 2, 3, 4, 5])
        #expect(steps.map(\.source) == [.system, .user, .agent, .agent, .system])
        #expect(steps[1].message == "Open Files.")
        #expect(steps[1].timestamp == steps[0].timestamp)
        // In the Mac's time order across videos, each with the step of its request; one of no step has none.
        #expect(built.events.map(\.seq) == [10, 11, 99, 12])
        #expect(built.events.map(\.step) == [3, 3, nil, 4])
        #expect(
            built.events.map(\.video) == [
                "video/video-1.mp4", "video/video-1.mp4", "video/video-1.mp4", "video/video-2.mp4",
            ])
        #expect(steps[2].extra?.osmates.events == [TrajectoryLines(first: 1, last: 2)])
        #expect(steps[3].extra?.osmates.events == [TrajectoryLines(first: 4, last: 4)])
        #expect(steps[0].extra?.osmates.events == nil)
    }

    @Test func judgesAPassOnlyByAnExitOfZero() {
        #expect(TrajectoryOutcome.judged(by: .check, exitCode: 0).result == .passed)
        #expect(TrajectoryOutcome.judged(by: .check, exitCode: 0).score == 1)
        #expect(TrajectoryOutcome.judged(by: .agent, exitCode: 2).score == 0)
        #expect(TrajectoryOutcome.judged(by: .agent, exitCode: 0, timedOut: true).result == .failed)
        #expect(TrajectoryOutcome.judged(by: .agent, exitCode: nil, signal: 15).result == .failed)
        #expect(TrajectoryOutcome(result: .error).score == nil)
        #expect(TrajectoryOutcome(result: .cancelled).score == nil)
    }

    @Test func readsOnlyItsOwnVersionAndPathsInsideTheEntry() throws {
        let entry = TrajectoryEntry(
            id: "t1-traj-1", task: TrajectoryTask(id: "t1", instruction: "Do it."),
            outcome: TrajectoryOutcome(result: .passed),
            files: [TrajectoryEntryFile(path: "images/a.png", bytes: 3, sha256: String(repeating: "a", count: 64))])
        let parsed = try TrajectoryEntry.parse(try entry.json)
        #expect(parsed == entry)
        #expect(parsed.trajectoryVersion == "ATIF-v1.6")
        for path in ["../x", "/etc/passwd", "a/../b", "a//b", "", "a\\b", "entry.json", "./a"] {
            var bad = entry
            bad.files = [TrajectoryEntryFile(path: path, bytes: 1, sha256: "")]
            #expect(throws: TrajectoryFormatError.self, "\(path)") { _ = try TrajectoryEntry.parse(try bad.json) }
        }
        var other = entry
        other.schemaVersion = "OSMates-trajectory-v2"
        #expect(throws: TrajectoryFormatError.version("OSMates-trajectory-v2")) {
            _ = try TrajectoryEntry.parse(try other.json)
        }
    }

    @Test func writesChecksumsAsShasumReadsThem() {
        let a = String(repeating: "a", count: 64)
        let b = String(repeating: "b", count: 64)
        let text = TrajectoryChecksums.text([("one/entry.json", b), ("manifest.json", a)])
        #expect(text == "\(a)  manifest.json\n\(b)  one/entry.json\n")
        let parsed = TrajectoryChecksums.parse(text)
        #expect(parsed.map(\.path) == ["manifest.json", "one/entry.json"])
        #expect(parsed.map(\.sha256) == [a, b])
        #expect(TrajectoryChecksums.parse("nothex  file\n").isEmpty)
    }

    @Test func namesTasksAsFoldersCan() {
        #expect(TrajectoryTask.isID("open-files_1.v2"))
        for bad in ["", ".hidden", "a/b", "a b", "é", String(repeating: "a", count: 129)] {
            #expect(!TrajectoryTask.isID(bad), "\(bad)")
        }
        let names = TrajectoryNames(prefix: "traj-1234abcd")
        #expect(names.clone(3) == "traj-1234abcd-3")
        #expect(names.entry(of: "traj-1234abcd-3", session: 1) == "traj-1234abcd-3")
        #expect(names.entry(of: "traj-1234abcd-3", session: 2) == "traj-1234abcd-3-2")
        #expect(TrajectoryNames().prefix.wholeMatch(of: /traj-[0-9a-f]{8}/) != nil)
    }

    @Test func namesTheInputsFileOfEachVideo() {
        #expect(RecordingFiles.inputs(2) == "inputs-2.jsonl")
        #expect(RecordingFiles.isOwn("inputs-2.jsonl"))
        #expect(!RecordingFiles.isOwn("inputs-02.jsonl"))
        #expect(!RecordingFiles.isOwn("inputs-../x.jsonl"))
        #expect(RecordingFiles.exported("inputs-2.jsonl") == "inputs/inputs-2.jsonl")
        #expect(RecordingFiles.videoNumber(of: "video-7.mp4") == 7)
        #expect(RecordingFiles.videoNumber(of: "screens/x.png") == nil)
        let date = Self.began
        let index = [
            RecordingIndexLine.inputs(
                at: date, file: "inputs-1.jsonl", video: "video-1.mp4", lines: 3, dropped: 0, bytes: 9,
                sha256: "abc")
        ]
        #expect(RecordingFiles.inputs(in: index).map(\.file) == ["inputs-1.jsonl"])
        #expect(RecordingFiles.inputs(in: index).map(\.video) == ["video-1.mp4"])
        #expect(index[0].dropped == nil)
    }

    @Test func onlyTheTrajectoryLevelKeepsInputs() {
        #expect(RecordingSetting.allCases.filter(\.keepsInputs) == [.trajectory])
        #expect(RecordingSetting.allCases.filter(\.recordsVideo) == [.video, .trajectory])
    }
}
