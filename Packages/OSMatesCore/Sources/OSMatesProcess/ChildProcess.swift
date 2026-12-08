import Darwin
import Foundation
import Synchronization

// The one runner of a program of this Mac that host code waits for, holding no thread while it runs: Swift
// concurrency has a thread a core, and one blocked in a pipe's read, a group's wait or waitUntilExit holds back the
// tasks behind it. Output and errors go to files, which never fill as a pipe would, and input comes from one. A run past
// its limit gets SIGTERM, and SIGKILL `killAfter` later; a cancel of the calling task ends it the same way. A program
// that cannot start throws a ToolFailure.
public enum ChildProcess {
    public static let killAfter = Duration.seconds(2)

    public struct Ran: Sendable {
        public var status: Int32
        public var output: Data
        public var errors: Data
        public var timedOut: Bool
        // The signal that ended it, whose number `status` then is.
        public var signal: Int32?
    }

    // `environment` nil is this process's, and `input` nil is /dev/null. `errorsInOutput` puts standard error into
    // `output` in the order the program wrote, and past `keeping` bytes the rest of a stream is dropped. A task
    // cancelled before the start starts nothing, and a cancelled run throws CancellationError once the program has
    // ended.
    public static func run(
        _ program: URL, _ arguments: [String] = [], environment: [String: String]? = nil, in folder: URL? = nil,
        input: Data? = nil, errorsInOutput: Bool = false, keeping kept: Int = .max, within limit: Duration
    ) async throws -> Ran {
        try Task.checkCancellation()
        let (output, errors) = try starting(program, arguments) {
            (try UnnamedFile(), try errorsInOutput ? nil : UnnamedFile())
        }
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }
        if let folder {
            process.currentDirectoryURL = folder
        }
        if let input {
            let file = try starting(program, arguments) { try UnnamedFile() }
            try file.writing.write(contentsOf: input)
            process.standardInput = file.reading
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        process.standardOutput = output.writing
        process.standardError = errors?.writing ?? output.writing
        let child = Child()
        let (status, signalled) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Int32, Bool), any Error>) in
                process.terminationHandler = { ended in
                    child.ended()
                    continuation.resume(
                        returning: (ended.terminationStatus, ended.terminationReason == .uncaughtSignal))
                }
                guard !child.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: notStarted(program, arguments, error))
                    return
                }
                child.started(process.processIdentifier, within: limit)
            }
        } onCancel: {
            child.cancel()
        }
        try Task.checkCancellation()
        return Ran(
            status: status, output: try output.contents(keeping: kept),
            errors: try errors?.contents(keeping: kept) ?? Data(), timedOut: child.timedOut,
            signal: signalled ? status : nil)
    }

    // A run of a tool for what it prints: one that does not exit with 0 within its limit throws a ToolFailure, which
    // names it as `shown`, or by its program and arguments.
    public static func succeeding(
        _ program: URL, _ arguments: [String] = [], shown: String? = nil, environment: [String: String]? = nil,
        in folder: URL? = nil, input: Data? = nil, keeping kept: Int = .max, quotesOutput: Bool = true,
        within limit: Duration
    ) async throws -> Ran {
        let command = shown ?? ToolFailure.command(program, arguments)
        let ran: Ran
        do {
            ran = try await run(
                program, arguments, environment: environment, in: folder, input: input, keeping: kept, within: limit)
        } catch var failure as ToolFailure {
            failure.command = command
            throw failure
        }
        if let failure = ToolFailure(command: command, ran: ran, within: limit, quotesOutput: quotesOutput) {
            throw failure
        }
        return ran
    }

    private static func notStarted(_ program: URL, _ arguments: [String], _ error: any Error) -> any Error {
        guard !(error is CancellationError) else { return error }
        return ToolFailure(
            command: ToolFailure.command(program, arguments), end: .notStarted(error.localizedDescription))
    }

    private static func starting<Result>(_ program: URL, _ arguments: [String], _ body: () throws -> Result) throws
        -> Result
    {
        do {
            return try body()
        } catch {
            throw notStarted(program, arguments, error)
        }
    }

    public struct Ended: Sendable {
        public var status: Int32
        // The signal that ended it, whose number `status` then is.
        public var signal: Int32?
        public var timedOut: Bool
    }

    // Process makes the program lead its own process group, so its limit and a cancel end what it started too.
    public static func run(
        _ program: URL, _ arguments: [String], environment: [String: String]?, in folder: URL?, output: FileHandle,
        errors: FileHandle, within limit: Duration
    ) async throws -> Ended {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }
        if let folder {
            process.currentDirectoryURL = folder
        }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        let child = Child(group: true)
        let ended = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Ended, any Error>) in
                process.terminationHandler = { ended in
                    child.ended()
                    let signalled = ended.terminationReason == .uncaughtSignal
                    continuation.resume(
                        returning: Ended(
                            status: ended.terminationStatus, signal: signalled ? ended.terminationStatus : nil,
                            timedOut: child.timedOut))
                }
                guard !child.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: notStarted(program, arguments, error))
                    return
                }
                child.started(process.processIdentifier, within: limit)
            }
        } onCancel: {
            child.cancel()
        }
        try Task.checkCancellation()
        return ended
    }

    // A file in the user's temporary folder that loses its name once both ends are open: what a program says, a
    // credential helper's secret among it, is never on disk under a name, and an ended osmatesd leaves none behind.
    private struct UnnamedFile {
        let writing: FileHandle
        let reading: FileHandle

        init() throws {
            let path = FileManager.default.temporaryDirectory.appending(path: "osmates-run-\(UUID().uuidString)")
                .path(percentEncoded: false)
            let writer = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard writer >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let reader = open(path, O_RDONLY | O_CLOEXEC)
            let failure = errno
            unlink(path)
            guard reader >= 0 else {
                close(writer)
                throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
            }
            writing = FileHandle(fileDescriptor: writer, closeOnDealloc: true)
            reading = FileHandle(fileDescriptor: reader, closeOnDealloc: true)
        }

        func contents(keeping kept: Int) throws -> Data {
            try (kept == .max ? reading.readToEnd() : reading.read(upToCount: kept)) ?? Data()
        }
    }

    // The started program's pid, signalled only before its end is known, so that a pid used again is left alone.
    private final class Child: Sendable {
        // Its process group too, which the program leads.
        private let group: Bool

        init(group: Bool = false) {
            self.group = group
        }

        private struct State {
            var pid: pid_t?
            var hasEnded = false
            var isCancelled = false
            var timedOut = false
            var bound: DispatchWorkItem?
        }

        // Not the cooperative pool, whose threads a busy process may all hold past a limit, nor .global(), which starts
        // nothing while they are busy.
        private static let timers = DispatchQueue(label: "com.osmates.child-process", qos: .userInitiated)

        private let state = Mutex(State())

        var isCancelled: Bool { state.withLock { $0.isCancelled } }
        var timedOut: Bool { state.withLock { $0.timedOut } }

        func started(_ pid: pid_t, within limit: Duration) {
            let cancelled = state.withLock { state -> Bool in
                guard !state.hasEnded else { return false }
                state.pid = pid
                guard !state.isCancelled else { return true }
                let bound = DispatchWorkItem { [self] in timeOut() }
                state.bound = bound
                Self.timers.asyncAfter(deadline: .now() + Self.seconds(limit), execute: bound)
                return false
            }
            if cancelled {
                end()
            }
        }

        func ended() {
            let bound = state.withLock { state in
                state.hasEnded = true
                defer { state.bound = nil }
                return state.bound
            }
            bound?.cancel()
        }

        func cancel() {
            state.withLock { $0.isCancelled = true }
            end()
        }

        private func timeOut() {
            let running = state.withLock { state -> Bool in
                guard !state.hasEnded else { return false }
                state.timedOut = true
                return true
            }
            if running {
                end()
            }
        }

        private func end() {
            guard send(SIGTERM) else { return }
            Self.timers.asyncAfter(deadline: .now() + Self.seconds(ChildProcess.killAfter)) { [self] in forceEnd() }
        }

        private static func seconds(_ duration: Duration) -> TimeInterval {
            Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        }

        private func send(_ signal: Int32) -> Bool {
            state.withLock { state in
                guard let pid = state.pid, !state.hasEnded else { return false }
                if !group || kill(-pid, signal) != 0 {
                    kill(pid, signal)
                }
                return true
            }
        }

        private func forceEnd() {
            state.withLock { state in
                guard let pid = state.pid else { return }
                // A group outlives its leader, and its id is not given out while a member lives: ESRCH when none does.
                if group, kill(-pid, SIGKILL) == 0 { return }
                if !state.hasEnded {
                    kill(pid, SIGKILL)
                }
            }
        }
    }
}
