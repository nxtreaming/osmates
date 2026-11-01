import Darwin
import Foundation
import Synchronization

// osmatesd's executable run as a child for handed files: a fault in a reader ends the child, not osmatesd (ADR-0090,
// ADR-0115, ADR-0117). posix_spawn with POSIX_SPAWN_CLOEXEC_DEFAULT gives it only standard input, its pipes and the
// handed descriptors, numbered from 3. The child prints one line, and says on standard error what failed.
enum ImageChild {
    struct Ran {
        var line: Data?
        // How it ended, such as "ended with status 1", without what it said.
        var ending: String
        var failure: String
    }

    // How long a child has to end after SIGTERM before SIGKILL.
    static let termination = DispatchTimeInterval.seconds(5)

    // The child's last line, and otherwise how it ended with what it said. `input` is its standard input, or `stdin`
    // bytes written to a pipe; `descriptors` become 3, 4 and on.
    static func run(
        _ executable: URL, arguments: [String], input: FileHandle? = nil, stdin: Data? = nil,
        descriptors: [Int32] = [], name: String
    ) async throws -> Ran {
        let spawned = try spawn(
            executable, arguments: arguments, input: input?.fileDescriptor, writesInput: stdin != nil,
            descriptors: descriptors, name: name)
        let (printed, written) = (PipeDrain(), PipeDrain())
        printed.start(FileHandle(fileDescriptor: spawned.output, closeOnDealloc: true))
        written.start(FileHandle(fileDescriptor: spawned.errors, closeOnDealloc: true))
        if let stdin, let pipe = spawned.input {
            let box = HandleBox(FileHandle(fileDescriptor: pipe, closeOnDealloc: true))
            Thread {
                // A child that ends early closes its end, and the write fails with EPIPE rather than a SIGPIPE; the
                // child's line or its end says why.
                try? box.handle.write(contentsOf: stdin)
                try? box.handle.close()
            }.start()
        }
        let waiter = ExitWaiter(pid: spawned.pid)
        let status = await withTaskCancellationHandler {
            await waiter.wait()
        } onCancel: {
            waiter.terminate(after: termination)
        }
        let line = await printed.data()
        let said = String(decoding: await written.data(), as: UTF8.self)
        try Task.checkCancellation()
        let ending = status.signal != 0 ? "ended with signal \(status.signal)" : "ended with status \(status.code)"
        return Ran(
            line: line.split(separator: UInt8(ascii: "\n")).last.map { Data($0) }, ending: ending,
            failure: said.isEmpty ? "\(name) \(ending)" : "\(name) \(ending): \(said)")
    }

    struct Spawned {
        var pid: pid_t
        var output: Int32
        var errors: Int32
        // The write end of a pipe to its standard input.
        var input: Int32?
    }

    // Each handed descriptor is first moved above 3 + N, so that no dup2 to 3...N+2 overwrites one not yet moved.
    static func spawn(
        _ executable: URL, arguments: [String], input: Int32?, writesInput: Bool, descriptors: [Int32], name: String
    ) throws -> Spawned {
        var output: [Int32] = [-1, -1]
        var errors: [Int32] = [-1, -1]
        var stdin: [Int32] = [-1, -1]
        var moved: [Int32] = []
        defer {
            for descriptor in moved { close(descriptor) }
        }
        guard pipe(&output) == 0, pipe(&errors) == 0, !writesInput || pipe(&stdin) == 0 else {
            let reason = String(cString: strerror(errno))
            for end in output + errors + stdin where end >= 0 { close(end) }
            throw ImageError.childFailed(name, "no pipe: \(reason)")
        }
        if writesInput {
            _ = fcntl(stdin[1], F_SETNOSIGPIPE, 1)
        }
        let floor = Int32(3 + descriptors.count)
        for descriptor in descriptors {
            let copy = fcntl(descriptor, F_DUPFD_CLOEXEC, floor)
            guard copy >= 0 else {
                let reason = String(cString: strerror(errno))
                for end in output + errors + stdin where end >= 0 { close(end) }
                throw ImageError.childFailed(name, "a handed file cannot be passed on: \(reason)")
            }
            moved.append(copy)
        }
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_set_qos_class_np(&attributes, QOS_CLASS_UTILITY)
        if writesInput {
            posix_spawn_file_actions_adddup2(&actions, stdin[0], 0)
        } else if let input {
            posix_spawn_file_actions_adddup2(&actions, input, 0)
        } else {
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        }
        posix_spawn_file_actions_adddup2(&actions, output[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errors[1], 2)
        for (index, descriptor) in moved.enumerated() {
            posix_spawn_file_actions_adddup2(&actions, descriptor, Int32(3 + index))
        }
        let argv = [executable.path] + arguments
        var pid: pid_t = 0
        let result = withArrayOfCStrings(argv) { argv in
            posix_spawn(&pid, executable.path, &actions, &attributes, argv, environ)
        }
        close(output[1])
        close(errors[1])
        if writesInput { close(stdin[0]) }
        guard result == 0 else {
            close(output[0])
            close(errors[0])
            if writesInput { close(stdin[1]) }
            throw ImageError.childFailed(name, String(cString: strerror(result)))
        }
        return Spawned(pid: pid, output: output[0], errors: errors[0], input: writesInput ? stdin[1] : nil)
    }

    private static func withArrayOfCStrings<Result>(
        _ strings: [String], _ body: ([UnsafeMutablePointer<CChar>?]) -> Result
    ) -> Result {
        let pointers = strings.map { strdup($0) } + [nil]
        defer {
            for pointer in pointers { free(pointer) }
        }
        return body(pointers)
    }
}

// A spawned child's end, waited for on a thread of its own, which a cancel ends with SIGTERM and then SIGKILL.
final class ExitWaiter: Sendable {
    struct Status: Sendable {
        var code: Int32
        var signal: Int32
    }

    let pid: pid_t
    private let state = Mutex<(status: Status?, waiter: CheckedContinuation<Status, Never>?)>((nil, nil))

    init(pid: pid_t) {
        self.pid = pid
        Thread { [self] in
            var raw: Int32 = 0
            while waitpid(pid, &raw, 0) < 0, errno == EINTR {}
            let signal = raw & 0x7F
            let status = Status(code: (raw >> 8) & 0xFF, signal: signal == 0x7F ? 0 : signal)
            let waiter = state.withLock { state in
                state.status = status
                defer { state.waiter = nil }
                return state.waiter
            }
            waiter?.resume(returning: status)
        }.start()
    }

    func wait() async -> Status {
        await withCheckedContinuation { continuation in
            let ended = state.withLock { state in
                if state.status == nil { state.waiter = continuation }
                return state.status
            }
            if let ended { continuation.resume(returning: ended) }
        }
    }

    var hasEnded: Bool { state.withLock { $0.status != nil } }

    func terminate(after grace: DispatchTimeInterval) {
        guard !hasEnded else { return }
        kill(pid, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) { [self] in
            if !hasEnded { kill(pid, SIGKILL) }
        }
    }
}

// A pipe read to its end on a thread of its own.
final class PipeDrain: Sendable {
    private let state = Mutex<(data: Data?, waiter: CheckedContinuation<Data, Never>?)>((nil, nil))

    func start(_ handle: FileHandle) {
        let box = HandleBox(handle)
        Thread {
            let data = box.handle.readDataToEndOfFile()
            let waiter = self.state.withLock { state in
                state.data = data
                defer { state.waiter = nil }
                return state.waiter
            }
            waiter?.resume(returning: data)
        }.start()
    }

    func data() async -> Data {
        await withCheckedContinuation { continuation in
            let read = state.withLock { state in
                if state.data == nil { state.waiter = continuation }
                return state.data
            }
            if let read { continuation.resume(returning: read) }
        }
    }
}
