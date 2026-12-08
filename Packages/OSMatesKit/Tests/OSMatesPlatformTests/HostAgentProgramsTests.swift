import Darwin
import Foundation
import OSMatesApplication
import OSMatesProcess
import Testing

@testable import OSMatesPlatform

// ADR-0203: the agent's program found as a shell would, its output, and how it ended. ChildProcessTests has its process
// group ended at its limit or a cancel.
@Suite(.timeLimit(.minutes(1))) struct HostAgentProgramsTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-agent-\(UUID().uuidString)")

    var output: String { folder.appending(path: "entry/agent/stdout.txt").path(percentEncoded: false) }
    var errors: String { folder.appending(path: "entry/agent/stderr.txt").path(percentEncoded: false) }

    func text(_ path: String) throws -> String {
        try String(contentsOfFile: path, encoding: .utf8)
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

    // Its exit is the run's result whatever it is; only a program that cannot start fails the run, saying which
    // (ADR-0244).
    @Test func aProgramThatCannotStartSaysWhich() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let program = folder.appending(path: "agent")
        try Data("not a program".utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)

        await #expect {
            _ = try await HostAgentPrograms().run(
                [program.path(percentEncoded: false), "--task", "one"], environment: [:],
                in: folder.path(percentEncoded: false), output: output, errors: errors, within: .seconds(30))
        } throws: { error in
            guard let failure = error as? ToolFailure, case .notStarted = failure.end else { return false }
            return failure.command == "\(program.path(percentEncoded: false)) --task one"
        }
    }

    // Ended at its limit: the signal, no exit code, and the limit named.
    @Test func givesTheSignalThatEndedItAtItsLimit() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let exit = try await HostAgentPrograms().run(
            ["sh", "-c", "exec sleep 30"], environment: [:], in: folder.path(percentEncoded: false), output: output,
            errors: errors, within: .milliseconds(500))
        #expect(exit == AgentProgramExit(exitCode: nil, signal: SIGTERM, timedOut: true))
    }

    @Test func findsAProgramOnPathOrBesideTheFolder() throws {
        #expect(try HostAgentPrograms.locate("sh", in: "/tmp", path: "/nowhere:/bin").path == "/bin/sh")
        #expect(try HostAgentPrograms.locate("/bin/sh", in: "/tmp", path: "").path == "/bin/sh")
        #expect(throws: (any Error).self) { try HostAgentPrograms.locate("no-such-agent", in: "/tmp", path: "/bin") }
    }
}
