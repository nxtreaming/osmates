import Foundation
import OSMatesDomain
import Synchronization

// One view in the worker: its socket read at once, never behind input, and written only as far as it takes now, the
// rest in ViewOutput's slots (ADR-0174 point 12).
final class RemoteViewSession: Sendable {
    static let markInterval = Duration.milliseconds(250)
    // A view whose end the socket couldn't take closes after this.
    static let endGrace = Duration.seconds(1)

    struct Received: Sendable {
        var item: ViewInputItem
        var bytes: Int
        var newestMark: UInt64
    }

    let id: UUID
    let gate: ViewInputGate
    private let channel: any ViewChannel
    private let state = Mutex(State())

    private struct State {
        var output = ViewOutput()
        // A message the socket took only part of, which goes on before any other.
        var partial: Data?
        var waitsForRoom = false
        var newestMark: UInt64 = 0
        var picture: (any ViewPicture)?
        var ended: RemoteViewEnd?
        var closed = false
    }

    init(id: UUID, gate: ViewInputGate, channel: any ViewChannel) {
        self.id = id
        self.gate = gate
        self.channel = channel
    }

    var end: RemoteViewEnd? { state.withLock { $0.ended } }

    func attach(_ picture: any ViewPicture) {
        state.withLock { $0.picture = picture }
    }

    // The mark goes first, then one every 250 ms until the view ends.
    func markEvery(_ interval: Duration = RemoteViewSession.markInterval) async {
        while end == nil, !Task.isCancelled {
            mark()
            try? await Task.sleep(for: interval)
        }
    }

    func mark() {
        let mark = gate.mark
        state.withLock { $0.newestMark = max($0.newestMark, mark) }
        send(.mark(milliseconds: mark))
    }

    // Every message toward the viewer goes here; a newer small one replaces one not yet written.
    func send(_ message: ViewMessage) {
        let taken = state.withLock { state in state.ended == nil && state.output.put(message) }
        guard taken else { return }
        flush()
    }

    // The viewer's messages until the socket ends or one isn't the view's: input goes to `input`, the rest to the
    // picture. Returns why the view ends, or nil when it ended otherwise.
    func read(input: @escaping @Sendable (Received) async -> Void) async -> RemoteViewEnd? {
        for await bytes in channel.messages {
            guard end == nil else { return nil }
            let message: ViewMessage
            do {
                message = try ViewMessage.decode(bytes, from: .toWorker)
            } catch {
                return .malformed
            }
            switch message {
            case .input(let item):
                let newestMark = state.withLock { $0.newestMark }
                await input(Received(item: item, bytes: bytes.count, newestMark: newestMark))
            case .ack, .alive, .keyFrame:
                guard let picture = state.withLock({ $0.picture }) else { continue }
                do {
                    try await picture.received(message)
                } catch {
                    return .malformed
                }
            default:
                return .malformed
            }
        }
        return end == nil ? .closed : nil
    }

    // Once: the gate closes before anything else, the picture writes no more, `ended` goes if the socket takes it,
    // then the socket closes.
    @discardableResult
    func finish(_ end: RemoteViewEnd) async -> Bool {
        gate.close()
        let picture = state.withLock { state -> (any ViewPicture)?? in
            guard state.ended == nil else { return nil }
            _ = state.output.put(.ended(end))
            state.ended = end
            defer { state.picture = nil }
            return .some(state.picture)
        }
        guard let picture else { return false }
        await picture?.end()
        flush()
        if state.withLock({ $0.output.isEmpty && $0.partial == nil }) {
            close()
        } else {
            Task { [weak self] in
                try? await Task.sleep(for: Self.endGrace)
                self?.close()
            }
        }
        return true
    }

    func close() {
        let first = state.withLock { state in
            defer { state.closed = true }
            return !state.closed
        }
        guard first else { return }
        channel.close()
    }

    // What the socket takes now, in ViewOutput's order; the rest waits for room.
    private func flush() {
        let finished = state.withLock { state -> Bool in
            guard !state.closed, !state.waitsForRoom else { return false }
            while true {
                guard let next = state.partial ?? state.output.next()?.encoded else {
                    return state.ended != nil
                }
                guard let written = channel.write(next) else {
                    state.partial = nil
                    state.output = ViewOutput()
                    return true
                }
                if written < next.count {
                    state.partial = Data(next.dropFirst(written))
                    state.waitsForRoom = true
                    channel.whenWritable { [weak self] in self?.roomCame() }
                    return false
                }
                state.partial = nil
            }
        }
        if finished, state.withLock({ $0.ended != nil }) {
            close()
        }
    }

    private func roomCame() {
        state.withLock { $0.waitsForRoom = false }
        flush()
    }
}
