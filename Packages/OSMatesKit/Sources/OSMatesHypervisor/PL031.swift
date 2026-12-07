import Foundation
import OSMatesDomain
import Synchronization
import os

// The ARM PL031 real-time clock (ARM DDI 0224): seconds since 1970, which the guest can set.
final class PL031: MMIODevice {
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")
    let base: UInt64
    let size = MemoryMap.deviceSize
    // What the clock was set to outlives the run, as a PC's battery-backed clock does (ADR-0065).
    private let file: URL?
    // A save's wait for its interval.
    private let saveWait: @Sendable () async throws -> Void
    private let now: @Sendable () -> Date
    private let queue = DispatchQueue(label: "com.osmates.hypervisor.rtc")
    private let state: Mutex<State>

    private struct State {
        // What the guest or the worker set the clock to, relative to the Mac's UTC clock.
        var offset: Int64
        // What the file holds: nil while it is missing or unreadable.
        var written: Int64?
        // The save that waits out its interval.
        var pending: Task<Void, Never>?
        // After the machine's stop, a save still waiting writes nothing.
        var isClosed = false
        var saves = 0
    }

    // The save interval counts on `clock`, the suspending clock as a dispatch deadline does (ADR-0109); `now` is the
    // Mac's UTC clock.
    init<C: Clock<Duration>>(
        base: UInt64, file: URL?, saveInterval: Duration = .seconds(1), clock: C = SuspendingClock(),
        now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.base = base
        self.file = file
        saveWait = { try await clock.sleep(until: clock.now.advanced(by: saveInterval), tolerance: nil) }
        self.now = now
        let kept = file.flatMap(Self.read)
        state = Mutex(State(offset: kept ?? 0, written: kept))
    }

    private static func read(_ file: URL) -> Int64? {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            logger.fault(
                "Cannot read the clock in \(file.path, privacy: .public): \(String(describing: error), privacy: .public)"
            )
            return nil
        }
        guard let offset = RealTimeClockOffset(data) else {
            logger.fault("\(file.path, privacy: .public) holds no clock; the clock starts at the Mac's UTC")
            return nil
        }
        return offset.seconds
    }

    var saves: Int {
        state.withLock { $0.saves }
    }

    var waitsToSave: Bool {
        state.withLock { $0.pending != nil }
    }

    private var seconds: Int64 {
        Int64(now().timeIntervalSince1970)
    }

    func read(at register: UInt64, width: Int) -> UInt64 {
        if let identification = PrimeCell.identification(at: register, peripheral: [0x31, 0x10, 0x04, 0x00]) {
            return identification
        }
        switch register {
        // The counter is 32 bits and wraps.
        case 0x000: return UInt64(UInt32(truncatingIfNeeded: seconds + state.withLock { $0.offset }))
        case 0x00C: return 1  // started
        default: return 0
        }
    }

    func write(_ value: UInt64, at register: UInt64, width: Int) {
        // The load register sets the time.
        guard register == 0x008 else { return }
        load(Int64(UInt32(truncatingIfNeeded: value)) - seconds)
    }

    // What the guest or the host set the clock to, written at most once an interval.
    func load(_ offset: Int64) {
        state.withLock { state in
            guard offset != state.offset else { return }
            state.offset = offset
            guard file != nil, state.pending == nil, !state.isClosed else { return }
            state.pending = Task { [self] in
                do {
                    try await saveWait()
                } catch {
                    return
                }
                queue.async { [self] in save() }
            }
        }
    }

    // On the queue, once the interval passed.
    private func save() {
        let offset = state.withLock { state -> Int64? in
            guard !state.isClosed else { return nil }
            state.pending = nil
            return state.offset
        }
        if let offset { store(offset) }
    }

    // Before the machine reports stopped: the last offset, also when the file is missing. A save that waits ends.
    func flush() {
        guard file != nil else { return }
        queue.sync {
            store(
                state.withLock { state in
                    state.isClosed = true
                    state.pending?.cancel()
                    state.pending = nil
                    return state.offset
                })
        }
    }

    // What the clock counts from the Mac's UTC clock, which goes on through a save as a PC's battery-backed clock does.
    struct SavedState: Codable, Equatable, Sendable {
        var offset: Int64
    }

    func capture() -> DeviceState {
        .clock(SavedState(offset: state.withLock { $0.offset }))
    }

    func restore(_ saved: DeviceState) throws {
        guard case .clock(let saved) = saved else { throw DeviceState.mismatch("the real-time clock", saved) }
        load(saved.offset)
    }

    // A snapshot's copy of the clock, which leaves the machine's own file as it is.
    func save(to copy: URL) throws {
        try RealTimeClockOffset(seconds: state.withLock { $0.offset }).encoded.write(to: copy, options: .atomic)
    }

    // On the queue. A write that fails is tried again at the next load and at the stop.
    private func store(_ offset: Int64) {
        guard let file, state.withLock({ $0.written }) != offset else { return }
        do {
            try RealTimeClockOffset(seconds: offset).encoded.write(to: file, options: .atomic)
        } catch {
            Self.logger.fault(
                "Cannot keep the clock in \(file.path, privacy: .public): \(String(describing: error), privacy: .public)"
            )
            return
        }
        let previous = state.withLock { state in
            defer {
                state.written = offset
                state.saves += 1
            }
            return state.written
        }
        if let previous, abs(previous - offset) <= 1 { return }
        Self.logger.notice(
            "The guest's clock is \(offset, privacy: .public) s from the Mac's UTC, \(previous.map { "was \($0) s" } ?? "kept for the first time", privacy: .public)"
        )
    }
}
