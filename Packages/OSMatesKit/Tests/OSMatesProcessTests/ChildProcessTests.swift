import Foundation
import OSMatesExpectations
import OSMatesProcess
import Testing

// The runner of the Mac's programs: what a program says and how it ends, its input, its limit and a cancel.
@Suite(.timeLimit(.minutes(1))) struct ChildProcessTests {
    static let shell = URL(filePath: "/bin/sh")

    static func marker() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "osmates-child-\(UUID().uuidString).pid")
    }

    static func written(in marker: URL) -> Int32? {
        (try? String(contentsOf: marker, encoding: .utf8)).flatMap {
            Int32($0.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    static func pid(in marker: URL) async throws -> Int32 {
        var pid: Int32?
        try await eventually(timeout: .seconds(30), every: .milliseconds(20)) {
            pid = written(in: marker)
            return pid != nil
        }
        return try #require(pid)
    }

    // Resolved, as `pwd -P` prints it: the temporary folder is under a symbolic link.
    static func folder() throws -> URL {
        guard let resolved = realpath(FileManager.default.temporaryDirectory.path, nil) else {
            throw POSIXError(.ENOENT)
        }
        defer { free(resolved) }
        return URL(filePath: String(cString: resolved)).appending(path: "osmates-child-\(UUID().uuidString)")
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

    @Test func putsTheErrorsInTheOutputInTheOrderWritten() async throws {
        let ran = try await ChildProcess.run(
            Self.shell, ["-c", "printf 'one '; printf 'two ' >&2; printf 'three'"], errorsInOutput: true,
            within: .seconds(30))
        #expect(ran.status == 0 && ran.errors.isEmpty)
        #expect(String(decoding: ran.output, as: UTF8.self) == "one two three")
    }

    @Test func keepsTheFirstBytesOfEachStream() async throws {
        let ran = try await ChildProcess.run(
            Self.shell, ["-c", "printf 'abcdef'; printf 'ghijkl' >&2"], keeping: 4, within: .seconds(30))
        #expect(ran.status == 0)
        #expect(String(decoding: ran.output, as: UTF8.self) == "abcd")
        #expect(String(decoding: ran.errors, as: UTF8.self) == "ghij")
    }

    @Test func runsWithTheGivenEnvironmentInTheGivenFolder() async throws {
        let folder = try Self.folder()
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
        if let pid = Self.written(in: marker) {
            #expect(kill(pid, 0) != 0, "the program ended")
        }
    }

    // The program ignores SIGTERM, and its sleep ends within the suite's limit should the kill not come.
    @Test func killsAProgramThatIgnoresSIGTERM() async throws {
        let marker = Self.marker()
        defer { try? FileManager.default.removeItem(at: marker) }
        let begun = ContinuousClock.now
        let ran = try await ChildProcess.run(
            Self.shell, ["-c", "trap '' TERM; echo $$ > '\(marker.path)'; exec sleep 40"], within: .milliseconds(500))
        #expect(ran.timedOut && ran.status == SIGKILL, "the kill ended it, not its sleep")
        #expect(ContinuousClock.now - begun >= ChildProcess.killAfter)
        if let pid = Self.written(in: marker) {
            #expect(kill(pid, 0) != 0, "the program ended")
        }
    }

    // A program the command started in the background holds its output open.
    @Test func endsOnceTheProgramEndsWhateverItStarted() async throws {
        let begun = ContinuousClock.now
        let ran = try await ChildProcess.run(Self.shell, ["-c", "echo started; sleep 30 &"], within: .seconds(20))
        #expect(!ran.timedOut && ran.status == 0)
        #expect(ContinuousClock.now - begun < .seconds(10))
    }

    @Test func endsPastItsLimitWhateverTheProgramStarted() async throws {
        let begun = ContinuousClock.now
        let ran = try await ChildProcess.run(Self.shell, ["-c", "sleep 30 & sleep 30"], within: .milliseconds(200))
        #expect(ran.timedOut)
        #expect(ContinuousClock.now - begun < .seconds(10))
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

    // Up to 10 seconds, so that a loaded host passes too.
    static func isGone(_ pid: Int32) async throws -> Bool {
        try await eventually(timeout: .seconds(10), every: .milliseconds(20)) { kill(pid, 0) != 0 }
        return kill(pid, 0) != 0
    }

    // The program leads a process group of its own, so its limit and a cancel end what it started too (ADR-0203).
    static func runLeading(_ script: String, within limit: Duration) async throws -> ChildProcess.Ended {
        try await ChildProcess.run(
            shell, ["-c", script], environment: nil, in: nil, output: .nullDevice, errors: .nullDevice, within: limit)
    }

    // The shell's `wait` holds it until its limit: a child that ignored SIGCHLD would return at once.
    @Test func endsTheProgramsGroupAtItsLimit() async throws {
        let marker = Self.marker()
        defer { try? FileManager.default.removeItem(at: marker) }
        let ended = try await Self.runLeading("sleep 30 & echo $! > '\(marker.path)'; wait", within: .milliseconds(500))
        #expect(ended.timedOut)
        #expect(ended.signal == SIGTERM)
        #expect(try await Self.isGone(Self.pid(in: marker)), "the sleep the program started went with its group")
    }

    @Test func killsAChildThatIgnoresSIGTERMAfterTheProgramEnded() async throws {
        let marker = Self.marker()
        defer { try? FileManager.default.removeItem(at: marker) }
        let ended = try await Self.runLeading(
            "(trap '' TERM; exec sleep 30) & echo $! > '\(marker.path)'; wait", within: .milliseconds(500))
        #expect(ended.timedOut && ended.signal == SIGTERM)
        #expect(try await Self.isGone(Self.pid(in: marker)), "SIGKILL reached the group after its leader ended")
    }

    @Test func aCancelEndsTheProgramsGroup() async throws {
        let marker = Self.marker()
        defer { try? FileManager.default.removeItem(at: marker) }
        let running = Task {
            try await Self.runLeading("sleep 30 & echo $! > '\(marker.path)'; wait", within: .seconds(30))
        }
        let child = try await Self.pid(in: marker)
        running.cancel()
        await #expect(throws: CancellationError.self) { _ = try await running.value }
        #expect(try await Self.isGone(child))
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

    @Test func aProgramThatIsNotThereSaysWhichCommandDidNotStart() async {
        let failure = await #expect(throws: ToolFailure.self) {
            _ = try await ChildProcess.run(URL(filePath: "/nonexistent/program"), ["-x", "a b"], within: .seconds(30))
        }
        #expect(failure?.command == "/nonexistent/program -x 'a b'")
        guard case .notStarted(let reason) = failure?.end else {
            Issue.record("\(String(describing: failure))")
            return
        }
        #expect(!reason.isEmpty)
    }

    @Test func aProgramEndedByASignalSaysWhich() async throws {
        let ran = try await ChildProcess.run(Self.shell, ["-c", "kill -9 $$"], within: .seconds(30))
        #expect(ran.signal == 9 && ran.status == 9)
        let exited = try await ChildProcess.run(Self.shell, ["-c", "exit 9"], within: .seconds(30))
        #expect(exited.signal == nil && exited.status == 9)
    }
}
