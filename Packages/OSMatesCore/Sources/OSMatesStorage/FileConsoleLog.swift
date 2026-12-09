import Darwin
import Foundation
import OSMatesApplication
import Synchronization
import os

// Console logs that a thread of their own writes, so that a guest's console never waits for the Mac's disk (ADR-0073).
public struct FileConsoleLogs: ConsoleLogs {
    // write(2): the bytes written, or minus the error number.
    public typealias Write = @Sendable (Int32, UnsafeRawBufferPointer) -> Int

    private let write: Write
    private let limits: FileConsoleLog.Limits
    private let clock: (any Clock<Duration>)?

    public init() {
        self.init(write: { descriptor, bytes in
            let written = Darwin.write(descriptor, bytes.baseAddress, bytes.count)
            return written >= 0 ? written : -Int(errno)
        })
    }

    // `clock` counts close's limit, which a test moves; without one a semaphore's timeout counts it, which needs no
    // thread of the cooperative pool.
    init(
        write: @escaping Write, limits: FileConsoleLog.Limits = FileConsoleLog.Limits(),
        clock: (any Clock<Duration>)? = nil
    ) {
        self.write = write
        self.limits = limits
        self.clock = clock
    }

    public func open(_ url: URL, lines: @escaping @Sendable (String) -> Void) throws -> any ConsoleLog {
        try FileConsoleLog(url: url, lines: lines, write: write, limits: limits, clock: clock)
    }
}

// The writer thread alone writes and closes `descriptor`.
final class FileConsoleLog: ConsoleLog {
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "storage")

    struct Limits: Sendable {
        // What waits for the file; a guest that prints faster than the disk takes it loses the rest from the file.
        var pending = 1 << 20
        var line = 1 << 10
        var file = 64 << 20
    }

    enum Drop: Hashable, Comparable {
        case behind
        case limit
        case refused(String)

        func reason(limits: Limits) -> String {
            switch self {
            case .behind: "the guest printed it faster than the Mac's disk took it"
            case .limit: "the log reached \(Int64(limits.file).formatted(.byteCount(style: .memory))) for this run"
            case .refused(let reason): "the volume refused it: \(reason)"
            }
        }
    }

    private struct State {
        var pending: [UInt8] = []
        // Of `pending`, the bytes of the notes on what was dropped.
        var notes = 0
        var line: [UInt8] = []
        // Guest bytes taken for the file this run.
        var taken = 0
        // Dropped since the last bytes the file took, which a note marks before the next ones.
        var dropped: [Drop: Int] = [:]
        var isClosing = false
    }

    private let state = Mutex(State())
    private let descriptor: Int32
    private let path: String
    private let lines: @Sendable (String) -> Void
    private let write: FileConsoleLogs.Write
    private let limits: Limits
    private let clock: (any Clock<Duration>)?
    private let wake = DispatchSemaphore(value: 0)
    private let closed = DispatchSemaphore(value: 0)

    init(
        url: URL, lines: @escaping @Sendable (String) -> Void, write: @escaping FileConsoleLogs.Write, limits: Limits,
        clock: (any Clock<Duration>)? = nil
    ) throws {
        descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else {
            throw StorageError.writeFailed(url.path, String(cString: strerror(errno)))
        }
        path = url.path
        self.lines = lines
        self.write = write
        self.limits = limits
        self.clock = clock
        let thread = Thread { [self] in writeUntilClosed() }
        thread.name = "Console log"
        thread.qualityOfService = .default
        thread.start()
    }

    func append(_ bytes: UnsafeRawBufferPointer) {
        guard !bytes.isEmpty else { return }
        var complete: [String] = []
        var started: [Drop] = []
        let signals = state.withLock { state -> Bool in
            guard !state.isClosing else { return false }
            for byte in bytes {
                if byte == 0x0A || byte == 0x0D {
                    if !state.line.isEmpty {
                        complete.append(String(decoding: state.line, as: UTF8.self))
                        state.line.removeAll(keepingCapacity: true)
                    }
                } else if state.line.count < limits.line {
                    state.line.append(byte)
                }
            }
            let wasEmpty = state.pending.isEmpty
            let room = max(0, limits.file - state.taken)
            let fits = min(bytes.count, room, max(0, limits.pending - state.pending.count))
            if fits > 0 {
                note(&state)
                state.pending.append(contentsOf: bytes.prefix(fits))
                state.taken += fits
            }
            let overLimit = max(0, bytes.count - room)
            let behind = bytes.count - fits - overLimit
            for (drop, count) in [(Drop.limit, overLimit), (.behind, behind)] where count > 0 {
                if state.dropped[drop] == nil { started.append(drop) }
                state.dropped[drop, default: 0] += count
            }
            return wasEmpty && !state.pending.isEmpty
        }
        for drop in started {
            Self.logger.notice(
                "The console log at \(self.path, privacy: .public) drops output: \(drop.reason(limits: self.limits), privacy: .public)"
            )
        }
        if signals {
            wake.signal()
        }
        for line in complete {
            lines(line)
        }
    }

    // A note for what was dropped goes before the bytes that come after it.
    private func note(_ state: inout State) {
        guard !state.dropped.isEmpty else { return }
        let note = Array(Self.note(state.dropped, limits: limits).utf8)
        state.pending.append(contentsOf: note)
        state.notes += note.count
        state.dropped = [:]
    }

    static func note(_ dropped: [Drop: Int], limits: Limits) -> String {
        dropped.sorted { $0.key < $1.key }.map { drop, count in
            "\n[OSMates dropped \(count) bytes of console output: \(drop.reason(limits: limits))]\n"
        }.joined()
    }

    func close(within limit: Duration) {
        let signals = state.withLock { state -> Bool in
            guard !state.isClosing else { return false }
            state.isClosing = true
            note(&state)
            return true
        }
        guard signals else { return }
        wake.signal()
        guard let clock else {
            _ = closed.wait(timeout: .now() + .nanoseconds(Int(limit / .nanoseconds(1))))
            return
        }
        let closed = closed
        let limiting = Task.detached {
            guard (try? await clock.sleep(for: limit)) != nil else { return }
            closed.signal()
        }
        closed.wait()
        limiting.cancel()
    }

    private func writeUntilClosed() {
        // The volume refused bytes since the file last took some: a note goes before the next.
        var refused: (count: Int, reason: String)?
        while true {
            wake.wait()
            var batch: [UInt8] = []
            let (notes, isClosing) = state.withLock { state -> (Int, Bool) in
                swap(&batch, &state.pending)
                defer { state.notes = 0 }
                return (state.notes, state.isClosing)
            }
            if !batch.isEmpty {
                var bytes = batch
                if let refused {
                    bytes = Array(Self.note([.refused(refused.reason): refused.count], limits: limits).utf8) + batch
                }
                if let failure = writeAll(bytes) {
                    if refused == nil {
                        Self.logger.error(
                            "The console log at \(self.path, privacy: .public) cannot be written, so output is dropped: \(failure, privacy: .public)"
                        )
                    }
                    refused = ((refused?.count ?? 0) + batch.count - notes, failure)
                } else {
                    refused = nil
                }
            }
            if isClosing, state.withLock({ $0.pending.isEmpty }) {
                Darwin.close(descriptor)
                closed.signal()
                return
            }
        }
    }

    // Nil once every byte is written; else why not.
    private func writeAll(_ bytes: [UInt8]) -> String? {
        bytes.withUnsafeBytes { buffer -> String? in
            var offset = 0
            while offset < buffer.count {
                let written = write(descriptor, UnsafeRawBufferPointer(rebasing: buffer[offset...]))
                if written == -Int(EINTR) { continue }
                guard written > 0 else {
                    return written == 0 ? "the file took no bytes" : String(cString: strerror(Int32(-written)))
                }
                offset += written
            }
            return nil
        }
    }
}
