import Foundation
import OSMatesAPI
import OSMatesDomain
import OSMatesTesting
import Testing

// The trajectory format's files as OSMates writes them meet the schemas the reference publishes (ADR-0203).
@Suite struct TrajectorySchemaTests {
    static func validator(_ name: String) throws -> SchemaValidator {
        let file = try #require(try APIDocument.File.trajectoryFiles(in: .commandLine).first { $0.name == name })
        return try SchemaValidator(file.schema)
    }

    static let machine = RecordedMachine(
        id: VirtualMachineID(), name: "traj-1234abcd-1", system: .linux, engine: .virtualization, width: 1920,
        height: 1080, setting: .trajectory, egress: .open)

    static let entry = TrajectoryEntry(
        id: "open-files-traj-1234abcd-1",
        task: TrajectoryTask(
            id: "open-files", instruction: "Open Files and make a folder named done.", machine: "ubuntu"),
        outcome: .judged(by: .check, exitCode: 0), eventCount: 2, steps: 6, recording: RecordingID(),
        session: "4242@1800000000", machine: machine,
        videos: [
            TrajectoryEntryVideo(
                file: "video/video-1.mp4", began: "2027-01-15T08:00:00.120Z", duration: .milliseconds(41_200),
                frames: 120, width: 1920, height: 1080)
        ],
        agent: TrajectoryAgentRun(
            command: ["/Users/me/agent.sh"], exitCode: 0, elapsed: .milliseconds(40_000)),
        started: "2027-01-15T07:59:30.000Z", ended: "2027-01-15T08:01:00.000Z",
        files: [
            TrajectoryEntryFile(path: "trajectory.json", bytes: 2048, sha256: String(repeating: "1", count: 64)),
            TrajectoryEntryFile(path: "events.jsonl", bytes: 300, sha256: String(repeating: "2", count: 64)),
        ],
        problems: ["Call 12 (input_actions #4) has no result in the trail."])

    @Test func anEntryMeetsItsSchema() throws {
        let violations = try Self.validator("trajectory-entry").violations(of: try Self.entry.json, mode: .strict)
        #expect(violations.isEmpty, "\(violations)")
        var failed = Self.entry
        failed.outcome = TrajectoryOutcome(result: .error, detail: "The clone did not start.")
        failed.agent = nil
        failed.recording = nil
        let others = try Self.validator("trajectory-entry").violations(of: try failed.json, mode: .strict)
        #expect(others.isEmpty, "\(others)")
    }

    @Test func eachKindOfEventMeetsItsSchema() throws {
        let validator = try Self.validator("trajectory-events")
        let actions: [InputAction] = [
            .press(Keystroke(.l, modifiers: [.control])), .keyDown(.shift), .keyUp(.shift), .type("hello"),
            .paste("text"), .move(to: DisplayPoint(x: 1, y: 2)),
            .click(at: DisplayPoint(x: 3, y: 4), button: .right, count: 1, modifiers: []),
            .buttonDown(.left, at: DisplayPoint(x: 5, y: 6)), .buttonUp(.left, at: DisplayPoint(x: 7, y: 8)),
            .drag(path: [DisplayPoint(x: 1, y: 1), DisplayPoint(x: 9, y: 9)], button: .left, modifiers: [.option]),
            .scroll(at: DisplayPoint(x: 2, y: 2), deltaX: 0, deltaY: -2.5, modifiers: []),
        ]
        for (number, action) in actions.enumerated() {
            let event = TrajectoryEvent(
                start: Double(number) / 10, end: Double(number) / 10 + 0.05, time: "2027-01-15T08:00:01.000Z",
                video: "video/video-1.mp4", step: number % 2 == 0 ? 3 : nil, seq: 40,
                input: try #require(
                    TrajectoryInput(action: action)))
            let violations = try validator.violations(of: try event.line, mode: .strict)
            #expect(violations.isEmpty, "\(action): \(violations)")
        }
    }

    @Test func aManifestMeetsItsSchema() throws {
        let manifest = TrajectoryManifest(
            created: Date(timeIntervalSince1970: 1_800_000_000),
            entries: [
                TrajectoryManifest.Entry(
                    path: "traj-1234abcd-1", id: Self.entry.id, task: Self.entry.task, outcome: Self.entry.outcome,
                    steps: 6, eventCount: 2, files: 2, bytes: 4096, sha256: String(repeating: "3", count: 64))
            ])
        let violations = try Self.validator("trajectory-manifest").violations(of: try manifest.json, mode: .strict)
        #expect(violations.isEmpty, "\(violations)")
    }
}
