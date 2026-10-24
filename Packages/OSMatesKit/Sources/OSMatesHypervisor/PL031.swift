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
    private let saveInterval: DispatchTimeInterval
    private let queue = DispatchQueue(label: "com.osmates.hypervisor.rtc")
    private let state: Mutex<State>

    private struct State {
        // What the guest or the worker set the clock to, relative to the Mac's UTC clock.
        var offset: Int64
        // What the file holds: nil while it is missing or unreadable.
        var written: Int64?
        var isPending = false
        // After the machine's stop, a save still waiting writes nothing.
        var isClosed = false
        var saves = 0
    }

    init(base: UInt64, file: URL?, saveInterval: DispatchTimeInterval = .seconds(1)) {
        self.base = base
        self.file = file
        self.saveInterval = saveInterval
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

    private static var now: Int64 {
        Int64(Date.now.timeIntervalSince1970)
    }

    func read(at register: UInt64, width: Int) -> UInt64 {
        if let identification = PrimeCell.identification(at: register, peripheral: [0x31, 0x10, 0x04, 0x00]) {
            return identification
        }
        switch register {
        // The counter is 32 bits and wraps.
        case 0x000: return UInt64(UInt32(truncatingIfNeeded: Self.now + state.withLock { $0.offset }))
        case 0x00C: return 1  // started
        default: return 0
        }
    }

    func write(_ value: UInt64, at register: UInt64, width: Int) {
        // The load register sets the time.
        guard register == 0x008 else { return }
        load(Int64(UInt32(truncatingIfNeeded: value)) - Self.now)
    }

    // What the guest or the host set the clock to, written at most once an interval.
    func load(_ offset: Int64) {
        let schedules = state.withLock { state in
            guard offset != state.offset else { return false }
            state.offset = offset
            guard file != nil, !state.isPending, !state.isClosed else { return false }
            state.isPending = true
            return true
        }
        if schedules {
            queue.asyncAfter(deadline: .now() + saveInterval) { [self] in
                let offset = state.withLock { state -> Int64? in
                    guard !state.isClosed else { return nil }
                    state.isPending = false
                    return state.offset
                }
                if let offset { store(offset) }
            }
        }
    }

    // Before the machine reports stopped: the last offset, also when the file is missing.
    func flush() {
        guard file != nil else { return }
        queue.sync {
            store(
                state.withLock { state in
                    state.isClosed = true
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
