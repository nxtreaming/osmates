import Foundation
import Testing

@testable import OSMatesPlatform

// The runner of the Mac's programs: what a program says and how it ends, its input, its limit and a cancel.
@Suite(.timeLimit(.minutes(1))) struct ChildProcessTests {
    static let shell = URL(filePath: "/bin/sh")

    static func marker() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "osmates-child-\(UUID().uuidString).pid")
    }

    // Up to 30 seconds, so that a loaded host passes too.
    static func pid(in marker: URL) async throws -> Int32 {
        let deadline = ContinuousClock.now + .seconds(30)
        var pid = ToolWatchdog.pid(in: marker)
        while pid == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            pid = ToolWatchdog.pid(in: marker)
        }
        return try #require(pid)
    }

    @Test func givesTheOutputTheErrorsAndTheStatus() async throws {
        let ran = try await ChildProcess.run(
            Self.shell, ["-c", "printf 'to output'; printf 'to errors' >&2; exit 3"], within: .seconds(30))
        #expect(ran.status == 3 && !ran.timedOut)
        #expect(String(decoding: ran.output, as: UTF8.self) == "to output")
        #expect(String(decoding: ran.errors, as: UTF8.self) == "to errors")
    }

    @Test func readsTheInputAndNothingWithoutOne() async throws {
        let input = Data("the registry's key\n".utf8)
        let fed = try await ChildProcess.run(URL(filePath: "/bin/cat"), input: input, within: .seconds(30))
        #expect(fed.status == 0 && fed.output == input)
        let none = try await ChildProcess.run(URL(filePath: "/bin/cat"), within: .seconds(30))
        #expect(none.status == 0 && none.output.isEmpty)
    }

    // Past a pipe's 64 KiB on both streams at once: neither holds the program.
    @Test func takesMoreThanAPipeHoldsOnBothStreams() async throws {
        let ran = try await ChildProcess.run(
            Self.shell, ["-c", "head -c 1048576 /dev/zero >&2; head -c 2097152 /dev/zero"], within: .seconds(30))
        #expect(ran.status == 0 && ran.errors.count == 1 << 20 && ran.output.count == 2 << 20)
    }

    @Test func runsWithTheGivenEnvironmentInTheGivenFolder() async throws {
        let folder = try HostFilesTests.temporaryRoot()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ran = try await ChildProcess.run(
            Self.shell, ["-c", #"printf '%s|%s' "$OSMATES_CHILD" "$(pwd -P)""#],
            environment: ["OSMATES_CHILD": "given", "PATH": "/usr/bin:/bin"], in: folder, within: .seconds(30))
        #expect(String(decoding: ran.output, as: UTF8.self) == "given|" + folder.path(percentEncoded: false))
    }

    @Test func endsAProgramPastItsLimit() async throws {
        let marker = Self.marker()
        defer { try? FileManager.default.removeItem(at: marker) }
        let begun = ContinuousClock.now
        let ran = try await ChildProcess.run(
            Self.shell, ["-c", "echo $$ > '\(marker.path)'; exec sleep 30"], within: .milliseconds(500))
        #expect(ran.timedOut && ran.status == SIGTERM)
        #expect(ContinuousClock.now - begun < .seconds(20), "SIGTERM ended it, not its sleep")
        if let pid = ToolWatchdog.pid(in: marker) {
            #expect(kill(pid, 0) != 0, "the program ended")
        }
    }

    // The program ignores SIGTERM and outlives the suite's limit: only the kill ends the run.
    @Test func killsAProgramThatIgnoresSIGTERM() async throws {
        let watchdog = ToolWatchdog(bound: .seconds(40))
        defer { watchdog.end() }
        let begun = ContinuousClock.now
        let ran = try await ChildProcess.run(
            Self.shell, ["-c", "trap '' TERM; echo $$ > '\(watchdog.marker.path)'; exec sleep 3600"],
            within: .milliseconds(500))
        #expect(ran.timedOut && ran.status == SIGKILL)
        #expect(ContinuousClock.now - begun >= ChildProcess.killAfter)
        #expect(await !watchdog.overran(), "the run ended the program, not the watchdog")
    }

    @Test func aCancelEndsTheProgram() async throws {
        let marker = Self.marker()
        defer { try? FileManager.default.removeItem(at: marker) }
        let running = Task {
            try await ChildProcess.run(
                Self.shell, ["-c", "echo $$ > '\(marker.path)'; exec sleep 30"], within: .seconds(60))
        }
        let pid = try await Self.pid(in: marker)
        let begun = ContinuousClock.now
        running.cancel()
        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(ContinuousClock.now - begun < .seconds(20), "the cancel ended it, not its sleep")
        #expect(kill(pid, 0) != 0, "the program ended")
    }

    @Test func aCancelledTaskStartsNothing() async throws {
        let marker = Self.marker()
        defer { try? FileManager.default.removeItem(at: marker) }
        let running = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ChildProcess.run(Self.shell, ["-c", "touch '\(marker.path)'"], within: .seconds(30))
        }
        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(!FileManager.default.fileExists(atPath: marker.path), "the program never started")
    }

    @Test func aProgramThatIsNotThereThrows() async {
        await #expect(throws: (any Error).self) {
            _ = try await ChildProcess.run(URL(filePath: "/nonexistent/program"), within: .seconds(30))
        }
    }
}
