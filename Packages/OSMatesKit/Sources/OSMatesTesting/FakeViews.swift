import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// A machine's picture for views, as tests drive it: each view's writer, what each received and whether it ended.
public final class FakeViewSource: ViewSource, Sendable {
    private struct State {
        var pictures: [UUID: FakeViewPicture] = [:]
        var opened: [UUID] = []
    }

    private let state = Mutex(State())

    public init() {}

    public func open(_ view: UUID, write: @escaping @Sendable (ViewMessage) -> Void) async throws -> any ViewPicture {
        let picture = FakeViewPicture(view: view, write: write)
        state.withLock { state in
            state.pictures[view] = picture
            state.opened.append(view)
        }
        return picture
    }

    public var opened: [UUID] { state.withLock { $0.opened } }

    public func picture(of view: UUID) -> FakeViewPicture? {
        state.withLock { $0.pictures[view] }
    }
}

public final class FakeViewPicture: ViewPicture, Sendable {
    public let view: UUID
    private let writer: @Sendable (ViewMessage) -> Void
    private let state = Mutex((received: [ViewMessage](), ended: false, refuses: false))

    init(view: UUID, write: @escaping @Sendable (ViewMessage) -> Void) {
        self.view = view
        writer = write
    }

    // What the source would write toward the viewer: a stream, frames, holds.
    public func write(_ message: ViewMessage) {
        guard !state.withLock({ $0.ended }) else { return }
        writer(message)
    }

    public func received(_ message: ViewMessage) async throws {
        let refuses = state.withLock { state in
            state.received.append(message)
            return state.refuses
        }
        if refuses {
            throw ServiceError.invalidInput("an acknowledgment of a frame not sent")
        }
    }

    public func end() async {
        state.withLock { $0.ended = true }
    }

    // Every message from now on is one the view's protocol doesn't take.
    public func refuseMessages() {
        state.withLock { $0.refuses = true }
    }

    public var received: [ViewMessage] { state.withLock { $0.received } }
    public var isEnded: Bool { state.withLock { $0.ended } }
}

// A view's socket in memory: what the viewer writes, and what the worker wrote, decoded. `room` bounds what each write
// takes, so a test makes the socket full; `makeRoom` gives the worker room again.
public final class FakeViewChannel: ViewChannel, Sendable {
    public let messages: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private struct State {
        var written = Data()
        var room: Int?
        var waiting: [@Sendable () -> Void] = []
        var closed = false
        var peerGone = false
    }

    private let state = Mutex(State())

    public init(room: Int? = nil) {
        (messages, continuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .unbounded)
        state.withLock { $0.room = room }
    }

    // The viewer writes a message.
    public func viewerSends(_ message: ViewMessage) {
        continuation.yield(message.encoded)
    }

    public func viewerSends(bytes: Data) {
        continuation.yield(bytes)
    }

    // The viewer closes its end.
    public func viewerCloses() {
        state.withLock { $0.peerGone = true }
        continuation.finish()
    }

    public func write(_ bytes: Data) -> Int? {
        state.withLock { state in
            guard !state.closed, !state.peerGone else { return nil }
            let taken = min(bytes.count, state.room ?? bytes.count)
            state.written.append(bytes.prefix(taken))
            if let room = state.room {
                state.room = room - taken
            }
            return taken
        }
    }

    public func whenWritable(_ handler: @escaping @Sendable () -> Void) {
        state.withLock { $0.waiting.append(handler) }
    }

    public func makeRoom(_ bytes: Int? = nil) {
        let waiting = state.withLock { state -> [@Sendable () -> Void] in
            state.room = bytes
            defer { state.waiting = [] }
            return state.waiting
        }
        for handler in waiting {
            handler()
        }
    }

    public func close() {
        let waiting = state.withLock { state -> [@Sendable () -> Void] in
            state.closed = true
            defer { state.waiting = [] }
            return state.waiting
        }
        continuation.finish()
        for handler in waiting {
            handler()
        }
    }

    public var isClosed: Bool { state.withLock { $0.closed } }
    public var writtenBytes: Int { state.withLock { $0.written.count } }

    // Every whole message the worker wrote, in order.
    public var written: [ViewMessage] { written(.toViewer) }

    public func written(_ direction: ViewMessage.Direction) -> [ViewMessage] {
        var reader = ViewMessageReader(direction: direction)
        reader.append(state.withLock { $0.written })
        var messages: [ViewMessage] = []
        while let message = try? reader.next() {
            messages.append(message)
        }
        return messages
    }
}

// osmatesd as the helper opens views through it: one end of a socket pair each, the worker's end kept for the test.
public final class FakeRemoteViewOpener: RemoteViewOpener, Sendable {
    private let state = Mutex(
        (opened: [(String, RemoteDeviceID)](), workers: [FileHandle](), refusal: ServiceError?.none))

    public init() {}

    public func openView(of machine: String, as device: RemoteDeviceID) async throws -> FileHandle {
        if let refusal = state.withLock({ $0.refusal }) { throw refusal }
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
            throw ServiceError.controlFailed("socketpair failed")
        }
        state.withLock { state in
            state.opened.append((machine, device))
            state.workers.append(FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true))
        }
        return FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
    }

    public func refuse(with error: ServiceError?) {
        state.withLock { $0.refusal = error }
    }

    public var opened: [(String, RemoteDeviceID)] { state.withLock { $0.opened } }

    // The worker's end of each view, in order.
    public var workers: [FileHandle] { state.withLock { $0.workers } }
}

// osmatesd's side of a device's views, for the router's tests: each open's machine and device, and a socket.
public final class FakeRemoteViewHosting: RemoteViewHosting, Sendable {
    private let state = Mutex(
        (opened: [(String, DeviceReference)](), refusal: ServiceError?.none, viewers: RemoteViewers()))

    public init() {}

    public func openRemoteView(of machine: String, for device: DeviceReference) async throws -> (
        opened: RemoteViewOpened, socket: FileHandle
    ) {
        if let refusal = state.withLock({ $0.refusal }) { throw refusal }
        state.withLock { $0.opened.append((machine, device)) }
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
            throw ServiceError.controlFailed("socketpair failed")
        }
        close(descriptors[1])
        return (RemoteViewOpened(view: UUID()), FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true))
    }

    public func refuse(with error: ServiceError?) {
        state.withLock { $0.refusal = error }
    }

    public var opened: [(String, DeviceReference)] { state.withLock { $0.opened } }

    public func viewers(after sequence: UInt64?, waiting wait: Duration) async throws -> RemoteViewers {
        state.withLock { $0.viewers }
    }

    public func show(_ viewers: RemoteViewers) {
        state.withLock { $0.viewers = viewers }
    }
}

// A guest's capture connection as tests play it: the events the test sends, and the credits and full requests the
// source gave, a frame's end taking one credit back as the guest's stream does.
public final class FakeCaptureChannel: CaptureChannel, Sendable {
    public let events: AsyncThrowingStream<CaptureEvent, any Error>
    private let continuation: AsyncThrowingStream<CaptureEvent, any Error>.Continuation
    private let counts = Counts()

    private final class Counts: Sendable {
        let state = Mutex((credits: 0, given: [Int](), fulls: UInt64(0), closed: false))
    }

    // The stream's iterator, which the source's one reading task calls.
    private final class Iterator: @unchecked Sendable {
        private var iterator: AsyncThrowingStream<CaptureEvent, any Error>.AsyncIterator

        init(_ stream: AsyncThrowingStream<CaptureEvent, any Error>) {
            iterator = stream.makeAsyncIterator()
        }

        func next() async throws -> CaptureEvent? {
            try await iterator.next()
        }
    }

    public init() {
        let counts = counts
        let (queued, continuation) = AsyncThrowingStream.makeStream(
            of: CaptureEvent.self, throwing: (any Error).self, bufferingPolicy: .unbounded)
        self.continuation = continuation
        let iterator = Iterator(queued)
        // As the guest's stream counts them: a credit goes back when the worker reads the frame's end.
        events = AsyncThrowingStream(unfolding: {
            let event = try await iterator.next()
            if case .frame? = event {
                counts.state.withLock { $0.credits = max(0, $0.credits - 1) }
            }
            return event
        })
    }

    public var credits: Int { counts.state.withLock { $0.credits } }
    // Each credit the source gave, in order.
    public var given: [Int] { counts.state.withLock { $0.given } }
    public var fullsAsked: UInt64 { counts.state.withLock { $0.fulls } }
    public var isClosed: Bool { counts.state.withLock { $0.closed } }

    public func give(_ credits: Int) throws {
        try counts.state.withLock { state in
            guard credits > 0, state.credits + credits <= CaptureLimits.maximumCredits else {
                throw ServiceError.invalidInput("more credits than may be out")
            }
            state.credits += credits
            state.given.append(credits)
        }
    }

    @discardableResult
    public func askFull() -> UInt64 {
        counts.state.withLock { state in
            state.fulls += 1
            return state.fulls
        }
    }

    public func close() {
        counts.state.withLock { $0.closed = true }
        continuation.finish()
    }

    // What the guest sends.
    public func send(_ event: CaptureEvent) {
        continuation.yield(event)
    }

    // The connection broke, as the guest's stream ends on a violation.
    public func fail() {
        continuation.finish(throwing: ServiceError.invalidInput("the capture connection broke its protocol"))
    }
}

// Each read takes the next queued answer, else waits a little and answers the last one again.
public final class FakeRemoteViewers: RemoteViewersService, Sendable {
    private let state = Mutex(
        (answers: [Result<RemoteViewers, ServiceError>](), asked: [UInt64?](), last: RemoteViewers()))

    public init() {}

    public func answer(_ viewers: RemoteViewers) {
        state.withLock { $0.answers.append(.success(viewers)) }
    }

    public func fail(_ error: ServiceError) {
        state.withLock { $0.answers.append(.failure(error)) }
    }

    public var asked: [UInt64?] { state.withLock { $0.asked } }

    public func remoteViewers(after sequence: UInt64?, waiting wait: Duration) async throws -> RemoteViewers {
        state.withLock { $0.asked.append(sequence) }
        let deadline = ContinuousClock.now + min(wait, .milliseconds(200))
        repeat {
            if let next = state.withLock({ $0.answers.isEmpty ? nil : $0.answers.removeFirst() }) {
                let viewers = try next.get()
                state.withLock { $0.last = viewers }
                return viewers
            }
            try await Task.sleep(for: .milliseconds(5))
        } while ContinuousClock.now < deadline
        return state.withLock { $0.last }
    }
}
