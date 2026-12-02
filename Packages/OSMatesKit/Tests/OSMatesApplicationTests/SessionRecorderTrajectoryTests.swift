import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// ADR-0203: the inputs the worker timed beside their video, and a tree after each step that changed the screen.
extension SessionRecorderTests {
    static let tree = AccessibilityTree(
        displayWidth: 1280, displayHeight: 800, scope: .focused,
        elements: [AccessibilityElement(ref: "k1", depth: 0, role: .window, native: "Window", name: "Files")],
        walked: 1)

    static func timed(_ seq: UInt64, _ text: String, at start: Double) -> TimedInput {
        var input = TrajectoryInput(action: .type)
        input.text = text
        return TimedInput(
            seq: seq, input: input, start: start, end: start + 0.2, time: "2027-01-15T08:00:01.000Z")
    }

    @Test func asksTheWorkerToTimeInputsOnATrajectorysVideo() async throws {
        recordsVideo(.trajectory)
        let recorder = recorder()
        _ = try await videoRecording(recorder)
        let start = try #require(source.videoStarts.first)
        #expect(start.limits.keepsInputs)
        await recorder.sessionEnded(Self.session)
    }

    @Test func keepsTheInputsTheWorkerTimedBesideTheirVideo() async throws {
        recordsVideo(.trajectory)
        let inputs = [Self.timed(20, "hello", at: 1.5), Self.timed(21, "world", at: 2.25)]
        source.endVideos(
            with: VideoSummary(
                bytes: 4, frames: 5, duration: 3, width: 1280, height: 800, end: .closed,
                began: "2027-01-15T08:00:00.000Z", inputs: inputs))
        let recorder = recorder()
        _ = try await videoRecording(recorder)
        await recorder.sessionEnded(Self.session)
        let end = try #require(videoEnds().first)
        #expect(end.began == "2027-01-15T08:00:00.000Z")
        let line = try #require(lines.first { $0.type == .inputs })
        #expect(line.file == "inputs-1.jsonl" && line.video == "video-1.mp4" && line.lines == 2)
        let data = try file("inputs-1.jsonl")
        #expect(line.sha256 == AuditDigest.sha256Hex(data) && line.bytes == UInt64(data.count))
        let read = try data.split(separator: 0x0A).map { try JSONDecoder().decode(TimedInput.self, from: Data($0)) }
        #expect(read == inputs)
        #expect(lines.last?.type == .close)
    }

    @Test func asksForNoInputsBelowTheTrajectoryLevel() async throws {
        recordsVideo(.video)
        let recorder = recorder()
        _ = try await videoRecording(recorder)
        #expect(source.videoStarts.first?.limits.keepsInputs == false)
        await recorder.sessionEnded(Self.session)
        #expect(!lines.contains { $0.type == .inputs })
    }

    @Test func readsATreeOfTheScreenAfterAStepThatChangedIt() async throws {
        recordsVideo(.trajectory)
        source.setTree(Self.tree)
        let recorder = recorder()
        hold()
        show(2)
        await serve(recorder, call(21, "perform", changes: true))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { lines.contains { $0.type == .tree } }
        let tree = try #require(lines.first { $0.type == .tree })
        #expect(tree.seq == 21 && tree.file == "trees/21.json")
        #expect(try JSONDecoder().decode(AccessibilityTree.self, from: try file("trees/21.json")) == Self.tree)
        #expect(screens(.after).first?.seq == 21)
        await recorder.sessionEnded(Self.session)
    }

    @Test func readsNoTreeBelowTheTrajectoryLevel() async throws {
        recordsVideo(.video)
        source.setTree(Self.tree)
        let recorder = recorder()
        hold()
        show(2)
        await serve(recorder, call(21, "perform", changes: true))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { !screens(.after).isEmpty }
        #expect(source.treeReads.isEmpty)
        await recorder.sessionEnded(Self.session)
    }

    @Test func saysWhenTheTreeCouldNotBeRead() async throws {
        recordsVideo(.trajectory)
        source.setTree(nil)
        let recorder = recorder()
        hold()
        show(2)
        await serve(recorder, call(21, "perform", changes: true))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            lines.contains { $0.type == .missed && $0.what == "tree" }
        }
        #expect(lines.first { $0.type == .missed && $0.what == "tree" }?.seq == 21)
        await recorder.sessionEnded(Self.session)
    }
}
