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
        // The VM Generation ID changed (ADR-0064).
        static let generation = Events(rawValue: 1 << 11)
    }

    private struct State {
        var pending: UInt32 = 0
        // The OS's driver read the selector since the last reset; the firmware never does.
        var isRead = false
        // While the machine is saved, the edges wait, and the bits gather (ADR-0064).
        var isQuiesced = false
        var owesEdge = false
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
                defer {
                    state.pending = 0
                    state.isRead = true
                }
                return state.pending
            })
    }

    func write(_ value: UInt64, at offset: UInt64, width: Int) {}

    // The bits are in before the edge, so the `_EVT` it starts reads them.
    func raise(_ events: Events) {
        let edges = state.withLock { state in
            state.pending |= events.rawValue
            state.owesEdge = state.isQuiesced
            return !state.isQuiesced
        }
        guard edges else { return }
        line(true)
        line(false)
    }

    func quiesce() {
        state.withLock { $0.isQuiesced = true }
    }

    func resume() {
        let owes = state.withLock { state in
            defer {
                state.isQuiesced = false
                state.owesEdge = false
            }
            return state.owesEdge
        }
        guard owes else { return }
        line(true)
        line(false)
    }

    struct SavedState: Codable, Equatable, Sendable {
        var pending: UInt32
        var isRead: Bool
        var owesEdge: Bool
    }

    func capture() -> DeviceState {
        state.withLock { .genericEvents(SavedState(pending: $0.pending, isRead: $0.isRead, owesEdge: $0.owesEdge)) }
    }

    // Quiesced, as the machine resumes its devices once its vCPUs may run.
    func restore(_ saved: DeviceState) throws {
        guard case .genericEvents(let saved) = saved else {
            throw DeviceState.mismatch("the generic event device", saved)
        }
        state.withLock { state in
            state = State(pending: saved.pending, isRead: saved.isRead, isQuiesced: true, owesEdge: saved.owesEdge)
        }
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
