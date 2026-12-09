import Foundation
import OSMatesDomain
import Synchronization

// A machine's forwards: sockets on the Mac's loopback, and a tunnel of the guest agent per connection (ADR-0084).
public actor PortForwarding {
    public struct Timing: Sendable {
        public var slotWait: Duration
        public var connect: Duration
        public var readWait: Duration
        // A UDP peer with no datagram either way this long is forgotten (RFC 4787 REQ-5).
        public var udpIdle: Duration
        public var noticeEvery: Duration
        public var retries: [Duration]
        public var retryEvery: Duration
        // The agent forgets a tunnel nothing asked about as long.
        public var silentAgent: Duration
        // A send the full queue stopped asks again after this, unless a read showed room first.
        public var roomPoll: Duration
        // What every wait and age above counts on.
        public var clock: any Clock<Duration>

        public init(
            slotWait: Duration = .seconds(10), connect: Duration = GuestTunnelLimits.connectTimeout,
            readWait: Duration = GuestTunnelLimits.maximumWait, udpIdle: Duration = .seconds(2 * 60),
            noticeEvery: Duration = .seconds(30),
            retries: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16)],
            retryEvery: Duration = .seconds(30), silentAgent: Duration = GuestTunnelLimits.idle,
            roomPoll: Duration = .milliseconds(250), clock: any Clock<Duration> = ContinuousClock()
        ) {
            self.slotWait = slotWait
            self.connect = connect
            self.readWait = readWait
            self.udpIdle = udpIdle
            self.noticeEvery = noticeEvery
            self.retries = retries
            self.retryEvery = retryEvery
            self.silentAgent = silentAgent
            self.roomPoll = roomPoll
            self.clock = clock
        }
    }

    // One read each, 4 opens and 4 sends or closes: 32 of the agent's 64 requests.
    public static let maximumTunnels = 24
    static let opensAtOnce = 4
    static let sendsAtOnce = 4
    static let macChunk = 256 * 1024

    private enum Listener {
        case stream(any StreamListener)
        case datagram(any DatagramListener)

        func stop() async {
            switch self {
            case .stream(let listener): await listener.stop()
            case .datagram(let listener): await listener.stop()
            }
        }
    }

    private struct Entry {
        var forward: PortForward
        var listener: Listener?
        var state: ForwardStatus.State
        // So that a late answer about an earlier socket is dropped.
        var generation = UUID()
        var dropped = 0
        var lastNotice: Duration?
        var retry: Task<Void, Never>?
    }

    private struct Connection {
        var key: PortForward.Key?
        var stream: (any HostStream)?
        var task: Task<Void, Never>?
    }

    private struct FlowKey: Hashable {
        var key: PortForward.Key
        var peer: HostPeer
    }

    private struct Flow {
        var id: UUID
        var datagrams: AsyncStream<Data>.Continuation
        var lastActive: Duration
        var agentDropped: UInt64 = 0
    }

    private let listening: any LoopbackListening
    private let calls: TunnelCalls
    private let record: @Sendable (VirtualMachineEvent.Kind) async -> Void
    private let log: @Sendable (String) -> Void
    private let timing: Timing
    private let now: @Sendable () -> Duration
    private var entries: [PortForward.Key: Entry] = [:]
    private var order: [PortForward.Key] = []
    private var connections: [UUID: Connection] = [:]
    private var flows: [FlowKey: Flow] = [:]
    private var usedSlots = 0
    private var holders: Set<UUID> = []
    private var slotWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private var isStopped = false

    // `agent` throws why the agent did not answer within 10 s of the guest's running time.
    public init(
        listening: any LoopbackListening, agent: @escaping @Sendable () async throws -> any GuestAgent,
        record: @escaping @Sendable (VirtualMachineEvent.Kind) async -> Void,
        log: @escaping @Sendable (String) -> Void = { _ in }, timing: Timing = Timing()
    ) {
        self.listening = listening
        let now = elapsedTime(on: timing.clock)
        calls = TunnelCalls(
            agent: agent, opens: Turnstile(Self.opensAtOnce), sends: Turnstile(Self.sendsAtOnce), timing: timing,
            now: now)
        self.record = record
        self.log = log
        self.timing = timing
        self.now = now
    }

    // MARK: - Forwards

    public func start(_ forwards: [PortForward]) async {
        isStopped = false
        for forward in forwards where entries[forward.key] == nil {
            order.append(forward.key)
            entries[forward.key] = Entry(forward: forward, state: .unavailable("not bound yet"))
            let generation = entries[forward.key]?.generation ?? UUID()
            do {
                try await listen(forward.key, generation: generation, probing: true)
            } catch {
                await unavailable(forward.key, generation: generation, because: error)
            }
        }
    }

    // A key already forwarded keeps its sockets; only new connections take the new target.
    public func add(_ forward: PortForward) async throws {
        if entries[forward.key] != nil {
            entries[forward.key]?.forward = forward
            return
        }
        order.append(forward.key)
        entries[forward.key] = Entry(forward: forward, state: .unavailable("not bound yet"))
        let generation = entries[forward.key]?.generation ?? UUID()
        do {
            try await listen(forward.key, generation: generation, probing: true)
        } catch {
            if entries[forward.key]?.generation == generation {
                entries[forward.key] = nil
                order.removeAll { $0 == forward.key }
            }
            throw ServiceError.forwardUnavailable(Self.reason(error, for: forward.key) + ".")
        }
    }

    // Returns once the forward's sockets are closed, so that a removal and an addition of the same port in one request
    // bind again.
    public func remove(_ key: PortForward.Key) async {
        await detach(key)?.stop()
    }

    // The forward goes at once, with its connections and flows; its listener is the caller's to stop.
    private func detach(_ key: PortForward.Key) -> Listener? {
        guard let entry = entries.removeValue(forKey: key) else { return nil }
        order.removeAll { $0 == key }
        entry.retry?.cancel()
        for (id, connection) in connections where connection.key == key {
            end(id, connection)
        }
        for (flowKey, flow) in flows where flowKey.key == key {
            flow.datagrams.finish()
            flows[flowKey] = nil
        }
        return entry.listener
    }

    public func statuses() -> [ForwardStatus] {
        order.compactMap { key in
            entries[key].map { entry in
                ForwardStatus(
                    forward: entry.forward, state: entry.state,
                    connections: connections.values.filter { $0.key == key }.count, dropped: entry.dropped)
            }
        }
    }

    public func stop() async {
        isStopped = true
        let listeners = order.compactMap { detach($0) }
        for (id, connection) in connections {
            end(id, connection)
        }
        for listener in listeners {
            await listener.stop()
        }
    }

    private func end(_ id: UUID, _ connection: Connection) {
        connection.stream?.close(reset: true)
        connection.task?.cancel()
        connections[id] = nil
    }

    private func listen(_ key: PortForward.Key, generation: UUID, probing: Bool) async throws {
        guard let forward = entries[key]?.forward else { return }
        let listener: Listener
        switch forward.transport {
        case .tcp: listener = .stream(try await listening.listenForStreams(on: forward.hostPort, probing: probing))
        case .udp: listener = .datagram(try await listening.listenForDatagrams(on: forward.hostPort))
        }
        guard entries[key]?.generation == generation, !isStopped else {
            await listener.stop()
            return
        }
        entries[key]?.listener = listener
        entries[key]?.state = .listening
        entries[key]?.retry = nil
        log("Forwarding \(forward.summary) from 127.0.0.1 and ::1.")
        switch listener {
        case .stream(let streams):
            Task { await self.serve(streams, key: key, generation: generation) }
        case .datagram(let datagrams):
            Task { await self.serve(datagrams, key: key, generation: generation) }
        }
    }

    private func unavailable(_ key: PortForward.Key, generation: UUID, because error: any Error) async {
        guard entries[key]?.generation == generation else { return }
        let reason = Self.reason(error, for: key)
        entries[key]?.listener = nil
        entries[key]?.state = .unavailable(reason)
        log("Not forwarding \(key.spoken): \(reason).")
        await record(.forwardUnavailable(forward: key.description, reason: reason))
        retry(key, generation: generation)
    }

    // Retries bind without reuse and never probe: a listener that held the port may still hold it.
    private func retry(_ key: PortForward.Key, generation: UUID) {
        let delays = timing.retries
        let every = timing.retryEvery
        let clock = timing.clock
        entries[key]?.retry = Task {
            var attempt = 0
            while !Task.isCancelled {
                let delay = attempt < delays.count ? delays[attempt] : every
                attempt += 1
                guard (try? await clock.sleep(for: delay)) != nil else { return }
                guard await self.listenAgain(key, generation: generation) else { return }
            }
        }
    }

    // False once the forward listens or is gone.
    private func listenAgain(_ key: PortForward.Key, generation: UUID) async -> Bool {
        guard let entry = entries[key], entry.generation == generation, entry.listener == nil, !isStopped else {
            return false
        }
        do {
            try await listen(key, generation: generation, probing: false)
            return false
        } catch {
            if entries[key]?.generation == generation {
                entries[key]?.state = .unavailable(Self.reason(error, for: key))
            }
            return true
        }
    }

    private func listenerEnded(_ key: PortForward.Key, generation: UUID) async {
        guard let entry = entries[key], entry.generation == generation, entry.listener != nil, !isStopped else {
            return
        }
        let renewed = UUID()
        entries[key]?.generation = renewed
        await unavailable(
            key, generation: renewed,
            because: LoopbackListenError.failed(
                address: "127.0.0.1:\(key.hostPort)", reason: "the socket stopped listening"))
    }

    // "127.0.0.1:8080 (tcp) is in use on the Mac; `lsof -nP -iTCP:8080` shows by what".
    static func reason(_ error: any Error, for key: PortForward.Key) -> String {
        guard let error = error as? LoopbackListenError else { return String(describing: error) }
        let transport = key.transport.rawValue
        switch error {
        case .inUse(let address):
            return "\(address) (\(transport)) is in use on the Mac; `lsof -nP -i\(transport.uppercased()):"
                + "\(key.hostPort)` shows by what"
        case .denied(let address):
            return "\(address) (\(transport)) cannot be bound: macOS lets only root bind ports below 1024"
        case .failed(let address, let reason):
            return "\(address) (\(transport)) cannot be bound: \(reason)"
        }
    }

    // MARK: - Refusals

    // The guest agent's client escaped the guest's text already.
    private func notice(_ key: PortForward.Key, _ reason: String) {
        guard entries[key] != nil else { return }
        let at = now()
        if let last = entries[key]?.lastNotice, at - last < timing.noticeEvery { return }
        entries[key]?.lastNotice = at
        let reason = GuestText.capped(reason)
        log("Refused a connection to \(key.spoken): \(reason)")
        let record = record
        Task { await record(.forwardRefused(forward: key.description, reason: reason)) }
    }

    // A guest's frame to [::1] can reach the Mac's stack without filtering; serve only the Mac's own loopback (ADR-0153).
    private func dropPeer(_ peer: HostPeer, of key: PortForward.Key) {
        entries[key]?.dropped += 1
        notice(key, "not from the Mac's loopback: \(peer.address)")
    }

    // The agent's count is the guest's to set, so it saturates rather than traps.
    private func dropped(_ count: Int, of key: PortForward.Key) {
        guard let dropped = entries[key]?.dropped else { return }
        let (sum, overflow) = dropped.addingReportingOverflow(count)
        entries[key]?.dropped = overflow ? .max : sum
    }

    // MARK: - Tunnel slots

    private func takeSlot(for id: UUID, waiting wait: Duration) async -> Bool {
        if usedSlots < Self.maximumTunnels {
            usedSlots += 1
            holders.insert(id)
            return true
        }
        guard wait > .zero else { return false }
        let clock = timing.clock
        let granted = await withCheckedContinuation { continuation in
            slotWaiters.append((id, continuation))
            Task {
                try? await clock.sleep(for: wait)
                self.stopWaiting(id)
            }
        }
        if granted {
            holders.insert(id)
        }
        return granted
    }

    private func stopWaiting(_ id: UUID) {
        guard let index = slotWaiters.firstIndex(where: { $0.id == id }) else { return }
        slotWaiters.remove(at: index).continuation.resume(returning: false)
    }

    private func releaseSlot(of id: UUID) {
        guard holders.remove(id) != nil else { return }
        if slotWaiters.isEmpty {
            usedSlots -= 1
        } else {
            slotWaiters.removeFirst().continuation.resume(returning: true)
        }
    }

    // A UDP peer takes the least recently used UDP peer's slot when none is free, and never waits.
    private func takeSlotForFlow(_ id: UUID) -> Bool {
        if usedSlots < Self.maximumTunnels {
            usedSlots += 1
            holders.insert(id)
            return true
        }
        guard let (oldest, flow) = flows.min(by: { $0.value.lastActive < $1.value.lastActive }) else { return false }
        flows[oldest] = nil
        flow.datagrams.finish()
        holders.remove(flow.id)
        if let connection = connections[flow.id] {
            end(flow.id, connection)
        }
        holders.insert(id)
        return true
    }

    private func ended(_ id: UUID) {
        connections[id] = nil
        releaseSlot(of: id)
    }

    // MARK: - TCP

    private func serve(_ listener: any StreamListener, key: PortForward.Key, generation: UUID) async {
        for await stream in listener.connections {
            accept(stream, on: key)
        }
        await listenerEnded(key, generation: generation)
    }

    private func accept(_ stream: any HostStream, on key: PortForward.Key) {
        guard let forward = entries[key]?.forward, !isStopped else {
            stream.close(reset: true)
            return
        }
        guard stream.peer.isLoopback else {
            dropPeer(stream.peer, of: key)
            stream.close(reset: true)
            return
        }
        let id = UUID()
        connections[id] = Connection(key: key, stream: stream)
        connections[id]?.task = Task { await self.carry(stream, forward: forward, id: id) }
    }

    private func carry(_ stream: any HostStream, forward: PortForward, id: UUID) async {
        defer { ended(id) }
        let key = forward.key
        guard await takeSlot(for: id, waiting: timing.slotWait) else {
            notice(key, "\(Self.maximumTunnels) connections are open, and none ended within \(timing.slotWait.spoken)")
            stream.close(reset: true)
            return
        }
        guard connections[id] != nil else { return }
        let tunnel: String
        do {
            tunnel = try await calls.open(.tcp, to: forward.guest, port: forward.guestPort)
        } catch {
            if !(error is CancellationError) {
                notice(key, Self.refusal(error))
            }
            stream.close(reset: true)
            return
        }
        guard connections[id] != nil else {
            calls.close(tunnel, reset: true)
            return
        }
        if let reset = await Self.pump(stream, tunnel: tunnel, calls: calls, timing: timing),
            connections[id] != nil
        {
            log("Reset a connection to \(key.spoken): \(reset)")
        }
    }

    // ssh's stream to the guest's localhost:port; throws when the agent cannot connect it.
    public func connect(toGuestPort port: UInt16, over stream: any HostStream) async throws {
        let id = UUID()
        connections[id] = Connection(stream: stream)
        guard await takeSlot(for: id, waiting: timing.slotWait) else {
            ended(id)
            stream.close(reset: true)
            throw ServiceError.guestAgentBusy("\(Self.maximumTunnels) connections to the guest are open.")
        }
        let tunnel: String
        do {
            tunnel = try await calls.open(.tcp, to: .localhost, port: port)
        } catch {
            ended(id)
            stream.close(reset: true)
            throw error
        }
        connections[id]?.task = Task {
            _ = await Self.pump(stream, tunnel: tunnel, calls: self.calls, timing: self.timing)
            self.ended(id)
        }
    }

    static func refusal(_ error: any Error) -> String {
        switch error {
        case ServiceError.guestConnectFailed(_, let reason): reason
        case ServiceError.guestAgentSilent(let silence): "the guest agent is not answering: \(silence)"
        case ServiceError.guestAgentUnavailable(let reason): "the guest agent is not answering: \(reason)"
        default: String(describing: error)
        }
    }

    private enum Half {
        case done
        case reset(String)
    }

    // Each half closes on its own (RFC 9293); a reset of either side resets both. Returns why it reset.
    private static func pump(
        _ stream: any HostStream, tunnel: String, calls: TunnelCalls, timing: Timing
    ) async -> String? {
        let room = RoomSignal()
        let reset = await withTaskGroup(of: Half.self) { group -> String? in
            group.addTask { await up(stream, tunnel: tunnel, calls: calls, room: room, timing: timing) }
            group.addTask { await down(stream, tunnel: tunnel, calls: calls, room: room) }
            var reset: String?
            for await half in group {
                if case .reset(let reason) = half, reset == nil {
                    reset = reason
                    stream.close(reset: true)
                    room.end()
                    group.cancelAll()
                }
            }
            return reset
        }
        calls.close(tunnel, reset: reset != nil)
        if reset == nil {
            stream.close(reset: false)
        }
        return reset
    }

    // Each send carries no more than the room the last one left, so a full queue costs empty sends that ask for room,
    // never bytes sent again.
    private static func up(
        _ stream: any HostStream, tunnel: String, calls: TunnelCalls, room signal: RoomSignal, timing: Timing
    ) async -> Half {
        var offset: UInt64 = 0
        var pending = Data()
        var room = GuestTunnelLimits.maximumQueued
        var poll = Duration.milliseconds(5)
        while true {
            if pending.isEmpty {
                do {
                    guard let data = try await stream.read(upTo: macChunk), !data.isEmpty else { break }
                    pending = data
                } catch {
                    return .reset("the Mac's side of the connection reset it")
                }
            }
            let sent: GuestTunnelTaken
            do {
                sent = try await calls.send(Data(pending.prefix(room)), at: offset, closing: false, to: tunnel)
            } catch {
                return half(after: error)
            }
            pending.removeFirst(min(Int(sent.taken - offset), pending.count))
            offset = sent.taken
            room = sent.room
            if pending.isEmpty {
                poll = .milliseconds(5)
            } else if room == 0 {
                await signal.wait(upTo: poll, on: timing.clock)
                poll = min(poll * 2, timing.roomPoll)
            }
        }
        do {
            _ = try await calls.send(Data(), at: offset, closing: true, to: tunnel)
            return .done
        } catch {
            return half(after: error)
        }
    }

    // Each chunk is written to the Mac before the next read, so the guest's side waits for a slow reader.
    private static func down(
        _ stream: any HostStream, tunnel: String, calls: TunnelCalls, room: RoomSignal
    ) async -> Half {
        var offset: UInt64 = 0
        while true {
            let chunk: GuestTunnelChunk
            do {
                chunk = try await calls.read(tunnel, .tcp, at: offset, room: room.isWanted)
            } catch {
                return half(after: error)
            }
            if chunk.room >= GuestTunnelLimits.roomMark {
                room.signal()
            }
            if !chunk.data.isEmpty {
                do {
                    try await stream.write(chunk.data)
                } catch {
                    return .reset("the Mac's side of the connection closed it")
                }
                offset += UInt64(chunk.data.count)
            }
            switch chunk.end {
            case nil: continue
            case .eof?:
                await stream.finishWriting()
                return .done
            case .reset?, .refused?: return .reset("the guest reset the connection")
            case .failed(let reason)?: return .reset("the guest's side failed: \(reason)")
            }
        }
    }

    private static func half(after error: any Error) -> Half {
        switch error {
        // The agent's side broke, which its read reports.
        case ServiceError.guestInputClosed: .done
        case is CancellationError: .reset("the forward or the machine stopped")
        default: .reset(refusal(error))
        }
    }

    // MARK: - UDP

    private func serve(_ listener: any DatagramListener, key: PortForward.Key, generation: UUID) async {
        for await datagram in listener.datagrams {
            receive(datagram, on: key, from: listener)
        }
        await listenerEnded(key, generation: generation)
    }

    private func receive(_ datagram: HostDatagram, on key: PortForward.Key, from listener: any DatagramListener) {
        guard let forward = entries[key]?.forward, !isStopped else { return }
        guard datagram.peer.isLoopback else { return dropPeer(datagram.peer, of: key) }
        guard datagram.data.count <= GuestTunnelFrames.maximumDatagram else { return dropped(1, of: key) }
        let flowKey = FlowKey(key: key, peer: datagram.peer)
        if let flow = flows[flowKey] {
            flows[flowKey]?.lastActive = now()
            flow.datagrams.yield(datagram.data)
            return
        }
        let id = UUID()
        guard takeSlotForFlow(id) else {
            dropped(1, of: key)
            notice(key, "\(Self.maximumTunnels) connections are open, all TCP")
            return
        }
        let (datagrams, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(256))
        continuation.yield(datagram.data)
        flows[flowKey] = Flow(id: id, datagrams: continuation, lastActive: now())
        connections[id] = Connection(key: key)
        let peer = datagram.peer
        connections[id]?.task = Task {
            await self.carry(datagrams, forward: forward, peer: peer, listener: listener, id: id, flowKey: flowKey)
        }
    }

    private enum FlowEnd {
        case idle
        case refused
        case ended(String)
    }

    private func carry(
        _ datagrams: AsyncStream<Data>, forward: PortForward, peer: HostPeer, listener: any DatagramListener,
        id: UUID, flowKey: FlowKey
    ) async {
        defer { flowEnded(id, flowKey) }
        let key = forward.key
        let tunnel: String
        do {
            tunnel = try await calls.open(.udp, to: forward.guest, port: forward.guestPort)
        } catch {
            // A flow the cap or the forward's removal ended.
            if !(error is CancellationError) {
                notice(key, Self.refusal(error))
            }
            return
        }
        let calls = calls
        let readWait = timing.readWait
        let end = await withTaskGroup(of: FlowEnd.self) { group -> FlowEnd in
            group.addTask { await Self.sendDatagrams(datagrams, tunnel: tunnel, calls: calls) }
            group.addTask {
                await self.receiveDatagrams(
                    tunnel: tunnel, peer: peer, listener: listener, flow: (flowKey, id), calls: calls, wait: readWait)
            }
            let first = await group.next() ?? .ended("")
            group.cancelAll()
            return first
        }
        calls.close(tunnel, reset: false)
        if case .refused = end {
            notice(key, "nothing listens on \(forward.guest.endpoint(forward.guestPort)) (udp) in the guest")
        }
    }

    private func flowEnded(_ id: UUID, _ flowKey: FlowKey) {
        if flows[flowKey]?.id == id {
            flows[flowKey]?.datagrams.finish()
            flows[flowKey] = nil
        }
        ended(id)
    }

    // A datagram the full queue does not take is dropped, as a full buffer drops it.
    private static func sendDatagrams(_ datagrams: AsyncStream<Data>, tunnel: String, calls: TunnelCalls) async
        -> FlowEnd
    {
        var offset: UInt64 = 0
        for await datagram in datagrams {
            let frame = GuestTunnelFrames.frame(datagram)
            do {
                offset = try await calls.send(frame, at: offset, closing: false, to: tunnel).taken
            } catch {
                return .ended(refusal(error))
            }
        }
        return .ended("the forward stopped")
    }

    private func receiveDatagrams(
        tunnel: String, peer: HostPeer, listener: any DatagramListener, flow current: (key: FlowKey, id: UUID),
        calls: TunnelCalls, wait: Duration
    ) async -> FlowEnd {
        let flowKey = current.key
        var offset: UInt64 = 0
        while true {
            let chunk: GuestTunnelChunk
            do {
                chunk = try await calls.read(tunnel, .udp, at: offset, room: false, waiting: wait)
            } catch {
                return .ended(Self.refusal(error))
            }
            offset += UInt64(chunk.data.count)
            let datagrams = GuestTunnelFrames.split(chunk.data) ?? []
            for datagram in datagrams {
                try? await listener.send(datagram, to: peer)
            }
            if !datagrams.isEmpty {
                flows[flowKey]?.lastActive = now()
            }
            if let flow = flows[flowKey], chunk.dropped > flow.agentDropped {
                dropped(Int(clamping: chunk.dropped - flow.agentDropped), of: flowKey.key)
                flows[flowKey]?.agentDropped = chunk.dropped
            }
            switch chunk.end {
            case .refused?: return .refused
            case .eof?, .reset?: return .ended("the guest's side ended")
            case .failed(let reason)?: return .ended(reason)
            case nil: break
            }
            // A peer the cap took the slot from, or one the forward's removal ended.
            guard let flow = flows[flowKey], flow.id == current.id else { return .ended("evicted") }
            if now() - flow.lastActive >= timing.udpIdle {
                return .idle
            }
        }
    }
}

// Each call is sent again while the agent does not answer, for as long as the agent keeps an unasked tunnel.
struct TunnelCalls: Sendable {
    let agent: @Sendable () async throws -> any GuestAgent
    let opens: Turnstile
    let sends: Turnstile
    let timing: PortForwarding.Timing
    let now: @Sendable () -> Duration

    func open(_ transport: ForwardTransport, to target: ForwardTarget, port: UInt16) async throws -> String {
        let request = GuestTunnelRequest(
            id: GuestTunnelRequest.newID(), transport: transport, target: target, port: port, timeout: timing.connect)
        do {
            try await opening(request)
            return request.id
        } catch is CancellationError {
            abandon(request)
            throw CancellationError()
        }
    }

    private func opening(_ request: GuestTunnelRequest) async throws {
        let first = try await agent()
        do {
            _ = try await opens.through { try await first.openTunnel(request) }
        } catch let error as ServiceError where Self.isSilence(error) {
            // The open may have reached the agent: it is asked for, and opened anew only when it never arrived.
            var asked = request
            asked.again = true
            let again = asked
            do {
                _ = try await self.again { agent in try await opens.through { try await agent.openTunnel(again) } }
            } catch ServiceError.noSuchGuestTunnel {
                _ = try await self.again { agent in try await opens.through { try await agent.openTunnel(request) } }
            }
        }
    }

    // An open the caller gave up on may still go through in the agent, which would hold the tunnel until it idles
    // out. Asked for again, it answers once it settles, and is then closed.
    private func abandon(_ request: GuestTunnelRequest) {
        var settled = request
        settled.again = true
        let asked = settled
        Task {
            guard (try? await again { agent in try await opens.through { try await agent.openTunnel(asked) } }) != nil
            else { return }
            try? await again { agent in try await sends.through { try await agent.closeTunnel(asked.id, reset: true) } }
        }
    }

    func send(_ data: Data, at offset: UInt64, closing: Bool, to tunnel: String) async throws -> GuestTunnelTaken {
        try await again { agent in
            try await sends.through { try await agent.sendTunnel(data, at: offset, closing: closing, to: tunnel) }
        }
    }

    func read(
        _ tunnel: String, _ transport: ForwardTransport, at offset: UInt64, room: Bool, waiting wait: Duration? = nil
    ) async throws -> GuestTunnelChunk {
        let wait = wait ?? timing.readWait
        return try await again { agent in
            try await agent.readTunnel(
                tunnel, transport, at: offset, length: GuestTunnelLimits.maximumChunk, waiting: wait, room: room)
        }
    }

    // Outside the caller's cancellation, which a reset follows.
    func close(_ tunnel: String, reset: Bool) {
        Task {
            try? await again { agent in try await sends.through { try await agent.closeTunnel(tunnel, reset: reset) } }
        }
    }

    private func again<Result: Sendable>(_ call: @Sendable (any GuestAgent) async throws -> Result) async throws
        -> Result
    {
        let started = now()
        while true {
            try Task.checkCancellation()
            do {
                return try await call(try await agent())
            } catch let error as ServiceError where Self.isSilence(error) {
                guard now() - started < timing.silentAgent else { throw error }
                try await timing.clock.sleep(for: .milliseconds(250))
            }
        }
    }

    static func isSilence(_ error: ServiceError) -> Bool {
        switch error {
        case .guestAgentUnavailable, .guestAgentSilent: true
        default: false
        }
    }
}

// At most `limit` callers inside at once; the others wait in order.
final class Turnstile: Sendable {
    private struct State {
        var inside = 0
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let limit: Int
    private let state = Mutex(State())

    init(_ limit: Int) {
        self.limit = limit
    }

    func through<Result>(_ body: () async throws -> Result) async rethrows -> Result {
        await enter()
        defer { leave() }
        return try await body()
    }

    private func enter() async {
        await withCheckedContinuation { continuation in
            let now = state.withLock { state in
                guard state.inside < limit else {
                    state.waiters.append(continuation)
                    return false
                }
                state.inside += 1
                return true
            }
            if now { continuation.resume() }
        }
    }

    private func leave() {
        let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard !state.waiters.isEmpty else {
                state.inside -= 1
                return nil
            }
            return state.waiters.removeFirst()
        }
        next?.resume()
    }
}

// A send the full queue stopped waits here for a read that shows room.
final class RoomSignal: Sendable {
    private struct State {
        var wanted = false
        var ended = false
        var waiter: CheckedContinuation<Void, Never>?
    }

    private let state = Mutex(State())

    var isWanted: Bool { state.withLock { $0.wanted } }

    func wait(upTo limit: Duration, on clock: any Clock<Duration>) async {
        var timer: Task<Void, Never>?
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let now = state.withLock { state in
                    guard !state.ended, !Task.isCancelled else { return true }
                    state.wanted = true
                    state.waiter = continuation
                    return false
                }
                if now {
                    continuation.resume()
                } else {
                    // Started once the waiter is stored, so that its signal cannot come first and be lost.
                    timer = Task { [weak self] in
                        guard (try? await clock.sleep(for: limit)) != nil else { return }
                        self?.signal()
                    }
                }
            }
        } onCancel: {
            signal()
        }
        timer?.cancel()
    }

    func signal() {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.wanted = false
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume()
    }

    func end() {
        state.withLock { $0.ended = true }
        signal()
    }
}

// Time on `clock` since this was asked.
private func elapsedTime<C: Clock<Duration>>(on clock: C) -> @Sendable () -> Duration {
    let start = clock.now
    return { start.duration(to: clock.now) }
}
