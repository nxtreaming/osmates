import Foundation
import OSMatesApplication
import Synchronization

// The PL011 and a Linux guest's virtio console write one log (ADR-0223). Each source keeps its own partial line: a whole
// line, ended by CR or LF or cut at a KiB as ADR-0073 keeps, goes to the log at once, and a partial one after 100 ms of
// quiet or at the end, so that one console's line never lands inside the other's.
final class ConsoleMerge: Sendable {
    enum Source: Int, CaseIterable, Sendable {
        case uart, virtio
    }

    static let quiet = Duration.milliseconds(100)
    static let lineLimit = 1 << 10

    private struct Partial {
        var bytes: [UInt8] = []
        var last = ContinuousClock.now
        var isWaiting = false
    }

    private struct State {
        var partials = Array(repeating: Partial(), count: Source.allCases.count)
        var isClosed = false
    }

    private let log: any ConsoleLog
    // The log never waits for its file, so lines reach it under this lock, in the order they ended.
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "com.osmates.hypervisor.console-merge", qos: .utility)

    init(log: any ConsoleLog) {
        self.log = log
    }

    func append(_ bytes: UnsafeRawBufferPointer, from source: Source) {
        guard !bytes.isEmpty else { return }
        let waits = state.withLock { state -> Bool in
            guard !state.isClosed else { return false }
            var partial = state.partials[source.rawValue]
            defer { state.partials[source.rawValue] = partial }
            for byte in bytes {
                partial.bytes.append(byte)
                if byte == 0x0A || byte == 0x0D || partial.bytes.count == Self.lineLimit {
                    write(&partial)
                }
            }
            partial.last = .now
            guard !partial.bytes.isEmpty, !partial.isWaiting else { return false }
            partial.isWaiting = true
            return true
        }
        if waits {
            wait(source, for: Self.quiet)
        }
    }

    // What waits goes to the log, which closes; later bytes are dropped.
    func close() {
        state.withLock { state in
            guard !state.isClosed else { return }
            state.isClosed = true
            for index in state.partials.indices {
                write(&state.partials[index])
            }
        }
        log.close()
    }

    private func wait(_ source: Source, for delay: Duration) {
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(delay / .nanoseconds(1)))) { [weak self] in
            self?.writeIfQuiet(source)
        }
    }

    private func writeIfQuiet(_ source: Source) {
        let remaining = state.withLock { state -> Duration? in
            var partial = state.partials[source.rawValue]
            defer { state.partials[source.rawValue] = partial }
            let quietFor = ContinuousClock.now - partial.last
            guard !state.isClosed, !partial.bytes.isEmpty, quietFor < Self.quiet else {
                if !state.isClosed { write(&partial) }
                partial.isWaiting = false
                return nil
            }
            return Self.quiet - quietFor
        }
        if let remaining {
            wait(source, for: remaining)
        }
    }

    private func write(_ partial: inout Partial) {
        guard !partial.bytes.isEmpty else { return }
        partial.bytes.withUnsafeBytes { log.append($0) }
        partial.bytes.removeAll(keepingCapacity: true)
    }
}
