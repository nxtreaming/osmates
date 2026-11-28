import Foundation
import OSMatesApplication
import OSMatesDomain
import os

// One MCPServer per `osmates mcp --mac` process, as `MCPEndpoint.sessionServer` makes them (ADR-0151 point 6).
public actor DeviceMCPSessions: DeviceSessionEndpoint {
    public struct Limits: Sendable {
        // As an HTTP session's (ADR-0150 point 9).
        public var idle: Duration
        public var cut: Duration
        // What a cut session keeps for its command; past it the session ends.
        public var kept: Int
        // What a drain gives the calls running to answer, within the helper's 15 seconds after SIGTERM.
        public var settle: Duration
        // The clock a session's idle time counts on, and the one a cut waits on, which tests move.
        var idleClock: @Sendable () -> ContinuousClock.Instant = { .now }
        var cutClock: any Clock<Duration> = ContinuousClock()

        public init(
            idle: Duration = .seconds(30 * 60), cut: Duration = .seconds(120), kept: Int = 64 << 20,
            settle: Duration = .seconds(5)
        ) {
            self.idle = idle
            self.cut = cut
            self.kept = kept
            self.settle = settle
        }
    }

    // osmatesd's copy of a session's lines, which `handOff` keeps for the next helper.
    public typealias Checkpoint = @Sendable (RemoteDetachedSession) async -> Void

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "remote")

    private let opener: any RemoteSessionOpener
    private let makeServer: MCPEndpoint.ServerMaker
    private let limits: Limits
    private let activity: @Sendable () -> Void
    private let checkpoint: Checkpoint
    private var sessions: [RemoteSessionID: DeviceMCPSession] = [:]
    // Sessions osmatesd kept from the previous helper, until their command comes back.
    private var detached: [RemoteSessionID: RemoteDetachedSession] = [:]
    // A session one connection takes back, and the later connections that wait for it.
    private var resuming: [RemoteSessionID: [CheckedContinuation<Void, Never>]] = [:]
    private var draining = false

    public init(
        opener: any RemoteSessionOpener, limits: Limits = Limits(), activity: @escaping @Sendable () -> Void = {},
        checkpoint: @escaping Checkpoint = { _ in }, makeServer: @escaping MCPEndpoint.ServerMaker
    ) {
        self.opener = opener
        self.limits = limits
        self.activity = activity
        self.checkpoint = checkpoint
        self.makeServer = makeServer
    }

    // Of connections that take a session back at once, the last holds it.
    public func open(_ hello: DeviceMCPHello, device: RemoteDeviceID, address: String) async throws
        -> DeviceAttachment
    {
        guard !draining else { throw ServiceError.remoteUnavailable("OSMates is being updated on this Mac") }
        guard let id = hello.resuming else { return try await start(hello, device: device, address: address) }
        while resuming[id] != nil {
            await withCheckedContinuation { resuming[id, default: []].append($0) }
        }
        resuming[id] = []
        defer {
            for waiter in resuming.removeValue(forKey: id) ?? [] {
                waiter.resume()
            }
        }
        return try await start(hello, device: device, address: address)
    }

    private func start(_ hello: DeviceMCPHello, device: RemoteDeviceID, address: String) async throws
        -> DeviceAttachment
    {
        guard !draining else { throw ServiceError.remoteUnavailable("OSMates is being updated on this Mac") }
        if let id = hello.resuming, let session = sessions[id] {
            guard let number = await session.takesBack(device: device, client: hello.client.key) else {
                throw ServiceError.remoteUnavailable("the session ended")
            }
            return DeviceAttachment(session: id, number: number)
        }
        let kept = hello.resuming.flatMap { detached[$0] }
        let link = try await opener.open(
            RemoteAgentHello(
                credential: .device(device, hello), era: .stdio, resuming: hello.resuming, address: address))
        guard !draining else {
            await link.close()
            throw ServiceError.remoteUnavailable("OSMates is being updated on this Mac")
        }
        if let id = hello.resuming {
            detached[id] = nil
        }
        let session = DeviceMCPSession(
            link: link, device: device, client: hello.client, address: address, limits: limits,
            checkpoint: checkpoint, makeServer: makeServer
        ) { [weak self] id in
            await self?.forget(id)
        }
        sessions[link.session.id] = session
        let handoff = kept?.handoff.flatMap { try? MCPHandoff.decode($0) }
        let number = await session.begin(resuming: handoff)
        return DeviceAttachment(session: link.session.id, number: number)
    }

    public func attach(_ attachment: DeviceAttachment, peer: DeviceSessionPeer) async {
        guard let session = sessions[attachment.session] else {
            await peer.end(Self.ended)
            return
        }
        await session.attach(peer, as: attachment.number)
    }

    public func receive(_ line: Data, on attachment: DeviceAttachment) async {
        activity()
        await sessions[attachment.session]?.receive(line, from: attachment.number)
    }

    // The command's input ended: its running calls get the server's finish limit, then the session ends in osmatesd.
    public func finish(_ attachment: DeviceAttachment) async {
        await sessions[attachment.session]?.finish(from: attachment.number)
    }

    // The connection was cut: the session waits 2 minutes for its command.
    public func cut(_ attachment: DeviceAttachment) async {
        await sessions[attachment.session]?.cut(from: attachment.number)
    }

    private func forget(_ id: RemoteSessionID) {
        sessions[id] = nil
    }

    // MARK: - The helper's

    public func keep(open: Set<RemoteSessionID>, detached kept: [RemoteDetachedSession], sequence: UInt64) async {
        for (id, session) in sessions where await session.ended(given: open, at: sequence) {
            sessions[id] = nil
            await session.end(telling: false, because: Self.ended)
        }
        detached = Dictionary(
            kept.filter { $0.era == .stdio && open.contains($0.id) && sessions[$0.id] == nil }.map { ($0.id, $0) }
        ) { first, _ in first }
    }

    public func sweep() async {
        for (id, session) in sessions where await session.isIdle(for: limits.idle, at: limits.idleClock()) {
            sessions[id] = nil
            await session.end(telling: true, because: Self.idle)
        }
    }

    // Every session settles at once, so the drain fits the helper's bound whatever their number.
    public func drain() async -> [RemoteDetachedSession] {
        draining = true
        let all = Array(sessions.values)
        sessions = [:]
        var handed = Array(detached.values)
        detached = [:]
        await withTaskGroup(of: RemoteDetachedSession?.self) { group in
            for session in all {
                group.addTask { await session.drain() }
            }
            for await kept in group {
                if let kept {
                    handed.append(kept)
                }
            }
        }
        return handed
    }

    public func closeAll() async {
        let all = Array(sessions.values)
        sessions = [:]
        detached = [:]
        for session in all {
            await session.end(telling: false, because: Self.ended)
        }
    }

    // A paired Mac that is no longer paired takes its sessions with it.
    public func endSessions(of device: RemoteDeviceID) async {
        for (id, session) in sessions where session.device == device {
            sessions[id] = nil
            await session.end(telling: true, because: Self.unpaired)
        }
    }

    public var count: Int { sessions.count }

    // The answers a cut session keeps for its command, which tests wait for.
    func keptCount(of id: RemoteSessionID) async -> Int {
        await sessions[id]?.keptCount ?? 0
    }

    static let ended = DeviceRefusal(
        code: ServiceError.EncodedCase.remoteUnavailable.rawValue, message: "the session ended on the other Mac")
    static let idle = DeviceRefusal(
        code: ServiceError.EncodedCase.remoteUnavailable.rawValue, message: "the session had no request for 30 minutes")
    static let unpaired = DeviceRefusal(
        code: ServiceError.EncodedCase.deviceNotAllowed.rawValue, message: "this Mac is no longer paired with it")
    static let superseded = DeviceRefusal(
        code: ServiceError.EncodedCase.remoteUnavailable.rawValue,
        message: "another connection of the command took the session back")
    static let updating = DeviceRefusal(
        code: ServiceError.EncodedCase.remoteUnavailable.rawValue,
        message: "OSMates is being updated on the other Mac; the command takes its session back")
    static let unsettled =
        "OSMates was updated on the other Mac before this call answered. Check what it did before you "
        + "ask again."
}

// Answers go to the latest attachment, or are kept while the connection is cut.
actor DeviceMCPSession {
    private enum Phase {
        case open
        // The command's input ended; its running calls get the server's finish limit to answer.
        case finishing
        // Its calls settle for the next helper.
        case draining
        case ended
    }

    nonisolated let device: RemoteDeviceID
    // As the other Mac found it, which osmatesd needs to open the session again after a hand-over.
    nonisolated let client: AgentClient
    private let link: any RemoteSessionLink
    private let address: String
    private let limits: DeviceMCPSessions.Limits
    private let checkpoint: DeviceMCPSessions.Checkpoint
    private let forget: @Sendable (RemoteSessionID) async -> Void
    private let server: MCPServer
    private var phase = Phase.open
    // The latest connection's number, and its peer while it is attached.
    private var number: UInt64 = 0
    private var peer: DeviceSessionPeer?
    private var kept: [Data] = []
    private var keptBytes = 0
    private var cutTimer: Task<Void, Never>?
    private var lastRequest: ContinuousClock.Instant
    // The session's lines as osmatesd last kept them.
    private var checkpointed: MCPHandoff?

    init(
        link: any RemoteSessionLink, device: RemoteDeviceID, client: AgentClient, address: String,
        limits: DeviceMCPSessions.Limits, checkpoint: @escaping DeviceMCPSessions.Checkpoint,
        makeServer: MCPEndpoint.ServerMaker, forget: @escaping @Sendable (RemoteSessionID) async -> Void
    ) {
        self.link = link
        self.device = device
        self.client = client
        self.address = address
        self.limits = limits
        self.checkpoint = checkpoint
        self.forget = forget
        lastRequest = limits.idleClock()
        let box = SessionBox()
        server = makeServer(link) { message, _ in await box.session?.deliver(message) }
        box.session = self
    }

    private final class SessionBox: @unchecked Sendable {
        weak var session: DeviceMCPSession?
    }

    nonisolated var id: RemoteSessionID { link.session.id }

    // A handoff's answers go to the command first, then its lines make the server again.
    func begin(resuming handoff: MCPHandoff?) async -> UInt64 {
        number += 1
        startCut()
        guard let handoff else { return number }
        kept = handoff.replies.map { Data($0.utf8) }
        keptBytes = kept.reduce(0) { $0 + $1.count }
        await server.resume(handoff)
        for line in handoff.unread.split(separator: UInt8(ascii: "\n")) where !line.isEmpty {
            await server.receive(Data(line))
        }
        await keepLines()
        return number
    }

    // The same Mac and the same client take it back; the connection that held it goes.
    func takesBack(device: RemoteDeviceID, client: String) async -> UInt64? {
        guard phase == .open, device == self.device, client == self.client.key else { return nil }
        number += 1
        let old = peer
        peer = nil
        startCut()
        await old?.end(DeviceMCPSessions.superseded)
        return number
    }

    // What was answered meanwhile goes first, in order, before anything newer.
    func attach(_ newPeer: DeviceSessionPeer, as attachment: UInt64) async {
        guard attachment == number, phase == .open else {
            await newPeer.end(phase == .open ? DeviceMCPSessions.superseded : DeviceMCPSessions.ended)
            return
        }
        cutTimer?.cancel()
        cutTimer = nil
        while !kept.isEmpty {
            let waiting = kept
            kept = []
            keptBytes = 0
            for line in waiting {
                await newPeer.send(line)
            }
            guard attachment == number, phase == .open else { return }
        }
        peer = newPeer
    }

    func receive(_ line: Data, from attachment: UInt64) async {
        guard attachment == number, phase == .open || phase == .draining else { return }
        lastRequest = limits.idleClock()
        await server.receive(line)
    }

    func cut(from attachment: UInt64) {
        guard attachment == number, phase == .open else { return }
        peer = nil
        startCut()
    }

    private func startCut() {
        cutTimer?.cancel()
        let (limit, attachment, clock) = (limits.cut, number, limits.cutClock)
        cutTimer = Task { [weak self] in
            try? await clock.sleep(for: limit)
            guard !Task.isCancelled else { return }
            await self?.cutEnded(attachment)
        }
    }

    // Nobody took it back within 2 minutes: it ends at once, its calls cancelled.
    private func cutEnded(_ attachment: UInt64) async {
        guard attachment == number, peer == nil, phase == .open else { return }
        await end(telling: true, because: nil)
    }

    private func deliver(_ message: JSONValue) async {
        guard phase != .ended, let line = StdioTransport.encoded(message) else { return }
        // The command gets no answer that needs a server osmatesd couldn't make again.
        if Self.isAnswer(message) {
            await keepLines()
        }
        if let peer {
            await peer.send(line)
            return
        }
        kept.append(line)
        keptBytes += line.count
        if keptBytes > limits.kept {
            await end(telling: true, because: DeviceMCPSessions.ended)
        }
    }

    private static func isAnswer(_ message: JSONValue) -> Bool {
        message["id"] != nil && (message["result"] != nil || message["error"] != nil)
    }

    // osmatesd keeps the lines that make the server again whenever they change, such as by an initialize.
    private func keepLines() async {
        guard phase == .open || phase == .finishing else { return }
        let lines = await server.sessionHandoff()
        guard lines != checkpointed, phase == .open || phase == .finishing else { return }
        checkpointed = lines
        await checkpoint(detached(lines))
    }

    private func detached(_ handoff: MCPHandoff) -> RemoteDetachedSession {
        RemoteDetachedSession(
            id: link.session.id, credential: link.session.credential, era: .stdio, address: address,
            handoff: try? handoff.encoded(), profile: link.session.profile, client: client)
    }

    // The command's input ended: the calls running get the server's finish limit, then the session ends in osmatesd.
    func finish(from attachment: UInt64) async {
        guard attachment == number, phase == .open else { return }
        phase = .finishing
        cutTimer?.cancel()
        await server.finish()
        guard phase == .finishing else { return }
        phase = .ended
        let last = peer
        peer = nil
        await forget(id)
        await link.end()
        await last?.end(nil)
    }

    // Doesn't wait for the cancelled calls, one of which may be what ended it.
    func end(telling: Bool, because reason: DeviceRefusal?) async {
        guard phase != .ended else { return }
        phase = .ended
        cutTimer?.cancel()
        let last = peer
        peer = nil
        kept = []
        keptBytes = 0
        await forget(id)
        await server.stop()
        if telling {
            await link.end()
        } else {
            await link.close()
        }
        await last?.end(reason)
    }

    // The handoff carries the server's lines, the answers the command hasn't had and what came meanwhile.
    func drain() async -> RemoteDetachedSession? {
        guard phase == .open || phase == .finishing else { return nil }
        phase = .draining
        cutTimer?.cancel()
        await server.settle(within: limits.settle, because: DeviceMCPSessions.unsettled)
        var handoff = await server.takeHandoff()
        handoff.replies = kept.map { String(decoding: $0, as: UTF8.self) }
        phase = .ended
        kept = []
        keptBytes = 0
        let last = peer
        peer = nil
        await server.stop()
        await link.close()
        await last?.end(DeviceMCPSessions.updating)
        return detached(handoff)
    }

    func ended(given open: Set<RemoteSessionID>, at sequence: UInt64) -> Bool {
        link.session.opened <= sequence && !open.contains(link.session.id)
    }

    func isIdle(for limit: Duration, at now: ContinuousClock.Instant) -> Bool {
        now - lastRequest >= limit
    }

    var keptCount: Int { kept.count }
}
