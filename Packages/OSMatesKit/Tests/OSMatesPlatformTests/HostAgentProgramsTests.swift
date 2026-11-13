import Darwin
import Foundation
import OSMatesApplication
import Testing

@testable import OSMatesPlatform

// ADR-0203: the agent's program, its output, and its process group ended at its limit or a cancel.
@Suite(.timeLimit(.minutes(1))) struct HostAgentProgramsTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-agent-\(UUID().uuidString)")

    var output: String { folder.appending(path: "entry/agent/stdout.txt").path(percentEncoded: false) }
    var errors: String { folder.appending(path: "entry/agent/stderr.txt").path(percentEncoded: false) }

    func text(_ path: String) throws -> String {
        try String(contentsOfFile: path, encoding: .utf8)
    }

    // Up to 30 seconds, so that a loaded host passes too.
    func pid(in path: String) async throws -> Int32 {
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            if let text = try? text(path), let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return pid
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CocoaError(.fileReadNoSuchFile)
    }

    @Test func writesItsOutputAndGivesItsExitAndEnvironment() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let exit = try await HostAgentPrograms().run(
            ["sh", "-c", "printf \"$OSMATES_MACHINE in $PWD\"; printf oops >&2; exit 3"],
            environment: ["OSMATES_MACHINE": "traj-1"], in: folder.path(percentEncoded: false), output: output,
            errors: errors, within: .seconds(30))
        #expect(exit == AgentProgramExit(exitCode: 3))
        #expect(try text(output).hasPrefix("traj-1 in "))
        #expect(try text(output).hasSuffix(folder.lastPathComponent))
        #expect(try text(errors) == "oops")
        let mode = try FileManager.default.attributesOfItem(atPath: output)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func endsWhatTheProgramStartedAtItsLimit() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let marker = folder.appending(path: "child.pid").path(percentEncoded: false)
        let exit = try await HostAgentPrograms().run(
            ["/bin/sh", "-c", "sleep 30 & echo $! > '\(marker)'; wait"], environment: [:],
            in: folder.path(percentEncoded: false), output: output, errors: errors, within: .milliseconds(500))
        #expect(exit.timedOut)
        #expect(exit.signal == SIGTERM)
        let child = try await pid(in: marker)
        let deadline = ContinuousClock.now + .seconds(10)
        while kill(child, 0) == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(kill(child, 0) != 0, "the sleep the program started went with its group")
    }

    @Test func killsAChildThatIgnoresTermAfterTheProgramEnded() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let marker = folder.appending(path: "child.pid").path(percentEncoded: false)
        let exit = try await HostAgentPrograms().run(
            ["/bin/sh", "-c", "(trap '' TERM; exec sleep 30) & echo $! > '\(marker)'; wait"], environment: [:],
            in: folder.path(percentEncoded: false), output: output, errors: errors, within: .milliseconds(500))
        #expect(exit.timedOut && exit.signal == SIGTERM)
        let child = try await pid(in: marker)
        let deadline = ContinuousClock.now + .seconds(10)
        while kill(child, 0) == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(kill(child, 0) != 0, "SIGKILL reached the group after its leader ended")
    }

    @Test func aCancelEndsTheProgramsGroup() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let marker = folder.appending(path: "child.pid").path(percentEncoded: false)
        let output = output
        let errors = errors
        let path = folder.path(percentEncoded: false)
        let run = Task {
            try await HostAgentPrograms().run(
                ["/bin/sh", "-c", "sleep 30 & echo $! > '\(marker)'; wait"], environment: [:], in: path,
                output: output, errors: errors, within: .seconds(30))
        }
        let child = try await pid(in: marker)
        run.cancel()
        await #expect(throws: CancellationError.self) { _ = try await run.value }
        let deadline = ContinuousClock.now + .seconds(10)
        while kill(child, 0) == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(kill(child, 0) != 0)
    }

    @Test func findsAProgramOnPathOrBesideTheFolder() throws {
        #expect(try HostAgentPrograms.locate("sh", in: "/tmp", path: "/nowhere:/bin").path == "/bin/sh")
        #expect(try HostAgentPrograms.locate("/bin/sh", in: "/tmp", path: "").path == "/bin/sh")
        #expect(throws: (any Error).self) { try HostAgentPrograms.locate("no-such-agent", in: "/tmp", path: "/bin") }
    }
}
