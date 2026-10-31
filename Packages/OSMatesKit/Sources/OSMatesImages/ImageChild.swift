import Foundation
import Synchronization

// osmatesd's executable run as a child for one handed file, its standard input: a fault in a reader ends the child,
// not osmatesd (ADR-0090, ADR-0115). The child prints one line, and says on standard error what failed.
enum ImageChild {
    struct Ran {
        var line: Data?
        var failure: String
    }

    // The child's last line, and otherwise how it ended with what it said.
    static func run(_ executable: URL, arguments: [String], input: FileHandle, name: String) async throws -> Ran {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = input
        process.qualityOfService = .utility
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        let launch = Launch()
        let (printed, written) = (PipeDrain(), PipeDrain())
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                process.terminationHandler = { _ in continuation.resume() }
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: ImageError.unpackerFailed(error.localizedDescription))
                    return
                }
                // Read while it runs, so that neither pipe fills and blocks it.
                printed.start(output.fileHandleForReading)
                written.start(errors.fileHandleForReading)
                if launch.ran() { process.terminate() }
            }
        } onCancel: {
            if launch.cancel() { process.terminate() }
        }
        let line = await printed.data()
        let said = String(decoding: await written.data(), as: UTF8.self)
        try Task.checkCancellation()
        let ending =
            process.terminationReason == .uncaughtSignal
            ? "\(name) ended with signal \(process.terminationStatus)"
            : "\(name) ended with status \(process.terminationStatus)"
        return Ran(
            line: line.split(separator: UInt8(ascii: "\n")).last.map { Data($0) },
            failure: said.isEmpty ? ending : "\(ending): \(said)")
    }
}

// A cancel that comes before the child runs finds nothing to end, so the child is ended as soon as it runs.
final class Launch: Sendable {
    private let state = Mutex((running: false, cancelled: false))

    // True when a cancel came first.
    func ran() -> Bool {
        state.withLock { state in
            state.running = true
            return state.cancelled
        }
    }

    // True when the child runs.
    func cancel() -> Bool {
        state.withLock { state in
            state.cancelled = true
            return state.running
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
