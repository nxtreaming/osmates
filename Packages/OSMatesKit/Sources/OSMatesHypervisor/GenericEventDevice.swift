import Synchronization

// QEMU's event selector of the generic event device: `_EVT` reads the pending events, and the read clears them
// (ADR-0050).
final class GenericEventDevice: MMIODevice, Resettable {
    // Bits 0 to 7 keep QEMU's meanings; the engine's own events take bits from 8 up.
    struct Events: OptionSet, Sendable {
        let rawValue: UInt32

        static let powerButton = Events(rawValue: 1 << 1)
        static let batteryStatus = Events(rawValue: 1 << 8)
        static let batteryInformation = Events(rawValue: 1 << 9)
        static let adapter = Events(rawValue: 1 << 10)
    }

    private struct State {
        var pending: UInt32 = 0
        // The OS's driver read the selector since the last reset; the firmware never does.
        var isRead = false
    }

    let base = MemoryMap.genericEvents
    let size = MemoryMap.deviceSize
    private let state = Mutex(State())
    private let line: @Sendable (Bool) -> Void
    private let isLineEnabled: @Sendable () -> Bool

    init(line: @escaping @Sendable (Bool) -> Void, isLineEnabled: @escaping @Sendable () -> Bool) {
        self.line = line
        self.isLineEnabled = isLineEnabled
    }

    func read(at offset: UInt64, width: Int) -> UInt64 {
        guard offset == 0 else { return 0 }
        return UInt64(
            state.withLock { state in
                defer { state = State(pending: 0, isRead: true) }
                return state.pending
            })
    }

    func write(_ value: UInt64, at offset: UInt64, width: Int) {}

    // The bits are in before the edge, so the `_EVT` it starts reads them.
    func raise(_ events: Events) {
        state.withLock { $0.pending |= events.rawValue }
        line(true)
        line(false)
    }

    // A press no driver takes would wait for the OS that boots next and shut it down at its first battery event. Linux
    // masks the line while `_EVT` runs, which the read covers.
    func press() {
        guard state.withLock({ $0.isRead }) || isLineEnabled() else { return }
        raise(.powerButton)
    }

    // The OS that boots next reads the registers as they are, and takes the line again before a press waits here.
    func reset() {
        state.withLock { $0 = State() }
    }
}
