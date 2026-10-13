import Synchronization

// The host writes of an NVMe controller, which a reset may leave running, and the commands that wait for them
// (ADR-0052). It never calls a job: `end` and `reset` return what their callers run once they hold no lock.
final class RunningWrites: Sendable {
    struct Token: Hashable, Sendable {
        fileprivate let id: Int
    }

    enum Admission: Sendable {
        case read
        // A write carries its token to `end`.
        case write(Token)
        case parked
        case stale
    }

    // How a parked command goes on: admitted, or stale after a reset.
    typealias Resume = @Sendable (Admission) -> Void

    private struct Write {
        var generation: Int
        var range: Range<UInt64>
    }

    private struct Parked {
        var range: Range<UInt64>
        var isWrite: Bool
        var resume: Resume
    }

    private struct State {
        // How many writes, of any generation, may be in a host call.
        let share: Int
        var generation = 0
        var running: [Int: Write] = [:]
        var nextToken = 0
        var parked: [Parked] = []

        func waits(_ range: Range<UInt64>, isWrite: Bool) -> Bool {
            if isWrite, running.count >= share { return true }
            return running.values.contains { $0.generation != generation && $0.range.overlaps(range) }
        }

        mutating func register(_ range: Range<UInt64>) -> Token {
            nextToken += 1
            running[nextToken] = Write(generation: generation, range: range)
            return Token(id: nextToken)
        }

        var older: Int { running.values.count(where: { $0.generation != generation }) }
    }

    private let state: Mutex<State>
    private let left = Atomic(0)

    init(share: Int) {
        state = Mutex(State(share: share))
    }

    // Writes of earlier generations still in a host call.
    var leftRunning: Int { left.load(ordering: .acquiring) }

    // A command of `generation` about to move `range`. A write registers, or parks behind its share; a read or a
    // write that overlaps a write of an earlier generation parks until it ends. Without `resume` nothing parks, and
    // `.parked` says that the command would have.
    func admit(_ range: Range<UInt64>, generation: Int, isWrite: Bool, resume: Resume?) -> Admission {
        if !isWrite, left.load(ordering: .acquiring) == 0 { return .read }
        return state.withLock { state in
            guard generation == state.generation else { return .stale }
            if state.waits(range, isWrite: isWrite) {
                if let resume { state.parked.append(Parked(range: range, isWrite: isWrite, resume: resume)) }
                return .parked
            }
            return isWrite ? .write(state.register(range)) : .read
        }
    }

    // The write's host call returned. Returns the parked commands that may go now, in the order they came.
    func end(_ token: Token) -> [@Sendable () -> Void] {
        state.withLock { state in
            guard state.running.removeValue(forKey: token.id) != nil else { return [] }
            var going: [@Sendable () -> Void] = []
            var index = 0
            while index < state.parked.count {
                let parked = state.parked[index]
                guard !state.waits(parked.range, isWrite: parked.isWrite) else {
                    index += 1
                    continue
                }
                state.parked.remove(at: index)
                let admission: Admission = parked.isWrite ? .write(state.register(parked.range)) : .read
                going.append { parked.resume(admission) }
            }
            left.store(state.older, ordering: .releasing)
            return going
        }
    }

    // A reset moved the controller on to `generation`: every parked command is stale, and every write still
    // running is of an earlier generation.
    func reset(to generation: Int) -> [@Sendable () -> Void] {
        state.withLock { state in
            state.generation = generation
            let parked = state.parked
            state.parked = []
            left.store(state.older, ordering: .releasing)
            return parked.map { parked in { parked.resume(.stale) } }
        }
    }
}
