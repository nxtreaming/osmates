import Darwin
import Foundation
import Synchronization

// VIRTIO 1.3, 5.10, whose section numbers these are; only the host connects, as on Virtualization.framework (ADR-0187).
final class VirtioSocket: VirtioPCIFunction, StatefulDevice, @unchecked Sendable {
    // Lock order: `deviceLock` guards the buffers and `resetsGuest`, then `table` guards the rest.

    static let hostCID: UInt64 = 2
    // The lowest a guest's context can be (5.10.4), as on Virtualization.framework.
    static let guestCID: UInt64 = 3
    // VIRTIO_VSOCK_F_STREAM (5.10.3); SEQPACKET is not offered.
    static let streamFeature: UInt64 = 1 << 0
    static let queueSize: UInt16 = 128
    // VIRTIO_VSOCK_EVENT_TRANSPORT_RESET (5.10.6.7).
    static let transportReset: UInt32 = 0
    // Where Linux's own ephemeral ports start.
    static let firstHostPort: UInt32 = 49152

    enum Queue {
        static let receive = 0
        static let transmit = 1
        static let event = 2
    }

    private let work = DispatchQueue(label: "com.osmates.hypervisor.virtio-vsock", qos: .userInitiated)
    private let scheduled = Mutex(false)
    private var receiveBuffers: [Virtqueue.Chain] = []
    private var eventBuffers: [Virtqueue.Chain] = []
    // A restored device tells the guest that every connection it had is gone before the host connects again.
    private var resetsGuest = false
    private let table = NSCondition()
    private var connections = SocketConnections(guestCID: VirtioSocket.guestCID)
    private var links: [SocketConnections.Key: SocketLink] = [:]
    private var waiters: [SocketConnections.Key: @Sendable (Bool) -> Void] = [:]
    private var nextPort = VirtioSocket.firstHostPort

    init(
        memory: GuestMemory, powerManaged: Bool = false, interruptLine: @escaping @Sendable (Bool) -> Void,
        sendMessage: @escaping @Sendable (UInt64, UInt32) -> Void
    ) {
        super.init(
            memory: memory, deviceType: 19, classCode: 0x07_8000, features: Self.streamFeature,
            queueSizes: [Self.queueSize, Self.queueSize, Self.queueSize], powerManaged: powerManaged,
            interruptLine: interruptLine, sendMessage: sendMessage)
    }

    // MARK: - Configuration (5.10.4)

    override func readDeviceSpecific(at offset: UInt64, width: Int) -> UInt64 {
        Self.read(AML.bytes(Self.guestCID), at: offset, width: width)
    }

    override func process(queue index: Int) {
        schedule()
    }

    override func driverReady() {
        schedule()
    }

    // With `deviceLock` held: the driver's buffers and the guest's connections go, and every host end hangs up.
    override func resetDeviceSpecific() {
        receiveBuffers = []
        eventBuffers = []
        resetsGuest = false
        endAll()
    }

    override func stop() {
        super.stop()
        work.sync {}
        endAll()
    }

    // Waits for the passes scheduled so far.
    func drain() {
        work.sync {}
    }

    private func endAll() {
        table.withLock {
            for key in connections.removeAll() {
                links.removeValue(forKey: key)?.hangUp()
            }
            for (_, waiter) in waiters {
                waiter(false)
            }
            waiters = [:]
            table.broadcast()
        }
    }

    // MARK: - Connections from the host

    func connect(toPort port: UInt32, within limit: Duration) async throws -> FileHandle {
        let ends = try Self.socketPair()
        let key: SocketConnections.Key
        do {
            key = try await open(toPort: port, within: limit)
        } catch {
            Darwin.close(ends.host)
            Darwin.close(ends.device)
            throw error
        }
        let link = SocketLink(socket: ends.device)
        let started = table.withLock {
            guard connections.isAccepted(key) else { return false }
            links[key] = link
            return true
        }
        guard started else {
            Darwin.close(ends.host)
            Darwin.close(ends.device)
            throw HypervisorError.guestAgentUnreachable("the guest ended the connection to vsock port \(port)")
        }
        link.start(
            name: "vsock \(port)", toGuest: { [weak self] in self?.pumpToGuest(key, link) },
            fromGuest: { [weak self] in self?.pumpFromGuest(key, link) })
        return FileHandle(fileDescriptor: ends.host, closeOnDealloc: true)
    }

    // The device's tests call it without `connect`'s host end.
    func open(toPort port: UInt32, within limit: Duration) async throws -> SocketConnections.Key {
        let answer = Answer()
        let key = try request(toPort: port) { accepted in answer.give(accepted) }
        let timer = DispatchWorkItem { answer.give(false) }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(
            deadline: .now() + .milliseconds(Int(limit / .milliseconds(1))), execute: timer)
        let accepted = await answer.value
        timer.cancel()
        guard accepted else {
            giveUp(key)
            throw HypervisorError.guestAgentUnreachable(
                "nothing in the guest accepted a connection to vsock port \(port)")
        }
        return key
    }

    // The device's reset answers no.
    func request(toPort port: UInt32, answered: @escaping @Sendable (Bool) -> Void) throws -> SocketConnections.Key {
        let ready = deviceLock.withLock { isDriverReady && !resetsGuest }
        guard ready else {
            throw HypervisorError.guestAgentUnreachable("the guest's driver has not taken its socket device yet")
        }
        let key: SocketConnections.Key? = table.withLock {
            for _ in 0..<SocketConnections.mostConnections * 2 {
                let candidate = SocketConnections.Key(host: nextPort, guest: port)
                nextPort = nextPort == UInt32.max ? Self.firstHostPort : nextPort + 1
                if connections.open(candidate) {
                    waiters[candidate] = answered
                    return candidate
                }
            }
            return nil
        }
        guard let key else {
            throw HypervisorError.guestAgentUnreachable(
                "the socket device has \(SocketConnections.mostConnections) connections")
        }
        schedule()
        return key
    }

    // A request the host stopped waiting for is reset, even one the guest accepted meanwhile.
    private func giveUp(_ key: SocketConnections.Key) {
        table.withLock {
            waiters[key] = nil
            connections.hostGone(key)
            table.broadcast()
        }
        schedule()
    }

    // `full` lasts until the guest gives credit.
    func give(_ data: Data, to key: SocketConnections.Key, waits: Bool = false) -> SocketConnections.Given {
        table.lock()
        defer { table.unlock() }
        while true {
            let given = connections.give(data, to: key)
            if given == .taken { schedule() }
            guard waits, given == .full else { return given }
            table.wait()
        }
    }

    func take(from key: SocketConnections.Key, upTo limit: Int, waits: Bool = false) -> SocketConnections.Taken {
        table.lock()
        defer { table.unlock() }
        while true {
            let taken = connections.take(from: key, upTo: limit)
            if case .bytes = taken { schedule() }
            guard waits, taken == .empty else { return taken }
            table.wait()
        }
    }

    func hostEnded(_ key: SocketConnections.Key) {
        table.withLock {
            connections.hostEnded(key)
            table.broadcast()
        }
        schedule()
    }

    func hostGone(_ key: SocketConnections.Key) {
        table.withLock {
            connections.hostGone(key)
            table.broadcast()
        }
        schedule()
    }

    // MARK: - Host ends

    private func pumpToGuest(_ key: SocketConnections.Key, _ link: SocketLink) {
        var buffer = [UInt8](repeating: 0, count: SocketConnections.largestPayload)
        while true {
            let count = Darwin.read(link.socket, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else {
                if count == 0 { hostEnded(key) } else { hostGone(key) }
                return
            }
            guard give(Data(buffer.prefix(count)), to: key, waits: true) == .taken else { return }
        }
    }

    private func pumpFromGuest(_ key: SocketConnections.Key, _ link: SocketLink) {
        while true {
            switch take(from: key, upTo: SocketConnections.largestPayload, waits: true) {
            case .bytes(let data):
                guard SocketLink.write(data, to: link.socket) else {
                    hostGone(key)
                    shutdown(link.socket, SHUT_WR)
                    return
                }
            case .empty, .finished, .gone:
                shutdown(link.socket, SHUT_WR)
                return
            }
        }
    }

    private static func socketPair() throws -> (host: Int32, device: Int32) {
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else {
            throw HypervisorError.guestAgentUnreachable(String(cString: strerror(errno)))
        }
        // No SIGPIPE from a host process that went away; the buffers hold a 1 MiB message.
        var on: Int32 = 1
        var size = Int32(1 << 20)
        for socket in sockets {
            setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(socket, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(socket, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        }
        return (sockets[0], sockets[1])
    }

    // MARK: - Saved state (ADR-0064)

    // Connections end with the run; a restore tells the guest with a transport reset.
    struct SavedState: Codable, Equatable, Sendable {
        var transport: TransportState
        var guestCID: UInt64
        var receiveHeads: [UInt16]
        var eventHeads: [UInt16]
    }

    func quiesce() {
        quiesceTransport()
        drain()
    }

    func resume() {
        resumeTransport()
        schedule()
    }

    func capture() -> DeviceState {
        deviceLock.withLock {
            .socket(
                SavedState(
                    transport: capturedTransport(), guestCID: Self.guestCID, receiveHeads: receiveBuffers.map(\.head),
                    eventHeads: eventBuffers.map(\.head)))
        }
    }

    func restore(_ saved: DeviceState) throws {
        let name = "the virtio socket device"
        guard case .socket(let saved) = saved else { throw DeviceState.mismatch(name, saved) }
        guard saved.guestCID == Self.guestCID else { throw DeviceState.invalid(name, "had another context") }
        try deviceLock.withLock {
            try restoreTransport(saved.transport, device: name)
            guard saved.receiveHeads.count <= Int(queues[Queue.receive].size),
                saved.eventHeads.count <= Int(queues[Queue.event].size)
            else { throw DeviceState.invalid(name, "holds more buffers than its queues") }
            do {
                receiveBuffers = try saved.receiveHeads.map {
                    try queues[Queue.receive].heldChain(from: $0, in: memory)
                }
                eventBuffers = try saved.eventHeads.map { try queues[Queue.event].heldChain(from: $0, in: memory) }
            } catch {
                throw DeviceState.invalid(name, "holds a buffer its rings do not describe")
            }
            resetsGuest = true
        }
    }

    // MARK: - Passes

    private func schedule() {
        let already = scheduled.withLock { scheduled in
            defer { scheduled = true }
            return scheduled
        }
        if !already { work.async { [weak self] in self?.pass() } }
    }

    // Repeats until a round changes nothing, as an answer can free room for more.
    private func pass() {
        while true {
            let round = deviceLock.withLock { () -> Round? in
                scheduled.withLock { $0 = false }
                guard isDriverReady, !isQuiesced else { return nil }
                return table.withLock { serve() }
            }
            guard let round else { return }
            for waiter in round.answered {
                waiter.answer(waiter.accepted)
            }
            if round.changed {
                table.withLock { table.broadcast() }
            }
            guard round.changed else { return }
        }
    }

    private struct Round {
        var changed = false
        var answered: [(answer: @Sendable (Bool) -> Void, accepted: Bool)] = []
    }

    // With `deviceLock` and the table's lock held.
    private func serve() -> Round {
        var round = Round()
        let sent: [Virtqueue.Chain]
        do {
            sent = try queues[Queue.transmit].takeAvailable(from: memory)
            let given = try queues[Queue.receive].takeAvailable(from: memory)
            eventBuffers += try queues[Queue.event].takeAvailable(from: memory)
            // A buffer too short for a header holds no packet; the driver gets it back empty.
            let short = given.filter { $0.writableLength < VsockHeader.size }
            receiveBuffers += given.filter { $0.writableLength >= VsockHeader.size }
            complete(short.map { (chain: $0, written: 0) }, on: Queue.receive)
            round.changed = !sent.isEmpty || !given.isEmpty
        } catch {
            needsReset()
            return round
        }
        for chain in sent {
            apply(
                Virtqueue.read(chain, from: memory, limit: VsockHeader.size + SocketConnections.largestPayload), &round)
        }
        complete(sent.map { (chain: $0, written: 0) }, on: Queue.transmit)
        if resetsGuest, !eventBuffers.isEmpty {
            let chain = eventBuffers.removeFirst()
            let written = Virtqueue.write(Data(AML.bytes(Self.transportReset)), into: chain, of: memory)
            complete(chain, written: written, on: Queue.event)
            resetsGuest = false
            round.changed = true
        }
        var delivered: [(chain: Virtqueue.Chain, written: Int)] = []
        while let chain = receiveBuffers.first, let next = connections.next(room: chain.writableLength) {
            receiveBuffers.removeFirst()
            let bytes = Data(next.packet.header.bytes) + next.packet.payload
            delivered.append((chain: chain, written: Virtqueue.write(bytes, into: chain, of: memory)))
            if let ended = next.ended {
                links.removeValue(forKey: ended)?.hangUp()
            }
        }
        complete(delivered, on: Queue.receive)
        round.changed = round.changed || !delivered.isEmpty
        return round
    }

    // The chain must hold the whole payload its header's length gives.
    private func apply(_ bytes: Data, _ round: inout Round) {
        guard let header = VsockHeader([UInt8](bytes.prefix(VsockHeader.size))),
            Int(header.length) <= SocketConnections.largestPayload,
            bytes.count >= VsockHeader.size + Int(header.length)
        else { return }
        let payload = bytes.dropFirst(VsockHeader.size).prefix(Int(header.length))
        for change in connections.receive(header, payload: Data(payload)) {
            switch change {
            case .accepted(let key), .refused(let key):
                if let waiter = waiters.removeValue(forKey: key) {
                    let accepted = change == .accepted(key)
                    round.answered.append((waiter, accepted))
                }
            case .ended(let key):
                links.removeValue(forKey: key)?.hangUp()
            }
        }
    }
}

// Closed once both of its threads are done with it.
final class SocketLink: Sendable {
    let socket: Int32
    private let users = Mutex(2)

    init(socket: Int32) {
        self.socket = socket
    }

    func start(name: String, toGuest: @escaping @Sendable () -> Void, fromGuest: @escaping @Sendable () -> Void) {
        for (suffix, body) in [("in", toGuest), ("out", fromGuest)] {
            let thread = Thread { [self] in
                body()
                release()
            }
            thread.name = "\(name) \(suffix)"
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    // What the guest had sent still reaches the host.
    func hangUp() {
        shutdown(socket, SHUT_RD)
    }

    private func release() {
        if users.withLock({ users in
            users -= 1
            return users
        }) == 0 {
            close(socket)
        }
    }

    static func write(_ data: Data, to socket: Int32) -> Bool {
        data.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return true }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(socket, start + offset, bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }
}

// One answer, the first given, to one waiter.
private final class Answer: Sendable {
    private let state = Mutex<(answer: Bool?, waiter: CheckedContinuation<Bool, Never>?)>((nil, nil))

    func give(_ accepted: Bool) {
        let waiter = state.withLock { state -> CheckedContinuation<Bool, Never>? in
            guard state.answer == nil else { return nil }
            state.answer = accepted
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(returning: accepted)
    }

    var value: Bool {
        get async {
            await withCheckedContinuation { continuation in
                let answer = state.withLock { state -> Bool? in
                    if state.answer == nil { state.waiter = continuation }
                    return state.answer
                }
                if let answer { continuation.resume(returning: answer) }
            }
        }
    }
}
