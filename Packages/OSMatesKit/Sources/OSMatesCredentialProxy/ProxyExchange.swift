import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// What a machine's listener serves at the moment of a request: its grants, the value of each active one only, and the
// policy whose address rules the service's connection follows.
public struct ProxyPlan: Sendable {
    public var entries: [CredentialPlanEntry]
    public var policy: EgressPolicy

    public init(entries: [CredentialPlanEntry], policy: EgressPolicy) {
        self.entries = entries
        self.policy = policy
    }

    public var hosts: Set<CredentialHost> { Set(entries.flatMap(\.hosts)) }
}

// The service's side of an exchange, by the grant's host name, under the machine's address rules.
public protocol UpstreamConnecting: Sendable {
    func connect(to host: CredentialHost, policy: EgressPolicy) async throws -> any ByteChannel
}

public struct UpstreamFailure: Error, Hashable, Sendable, CustomStringConvertible {
    public var type: ProxyStatus.ErrorType
    public var detail: String

    public init(_ type: ProxyStatus.ErrorType, _ detail: String) {
        self.type = type
        self.detail = detail
    }

    public var description: String { detail }
}

// One guest connection to a granted host, from its first request to its close (ADR-0160 points 8 and 9): each request
// read strictly, its placeholder put in its place, sent on with identity encoding, and the response's fields, body,
// trailers and WebSocket messages scanned for the values the request could have carried.
final class ProxyExchange: @unchecked Sendable {
    struct Timing: Sendable {
        var idle = Duration.seconds(120)
        var read = Duration.seconds(120)
    }

    private let guest: any ByteChannel
    private let host: CredentialHost
    private let machine: VirtualMachineID
    private let plan: @Sendable () async -> ProxyPlan?
    private let connector: any UpstreamConnecting
    // Returns once a credential given is no longer granted for the host, or the caller is cancelled.
    private let grantEnd: @Sendable (Set<CredentialID>) async -> Void
    private let emit: @Sendable (CredentialExchange) -> Void
    private let timing: Timing
    private var upstream: (channel: any ByteChannel, reader: ChannelReader)?
    // Of the exchange under way.
    private var cut = ExchangeCut()

    init(
        guest: any ByteChannel, host: CredentialHost, machine: VirtualMachineID,
        plan: @escaping @Sendable () async -> ProxyPlan?,
        grantEnd: @escaping @Sendable (Set<CredentialID>) async -> Void, connector: any UpstreamConnecting,
        emit: @escaping @Sendable (CredentialExchange) -> Void, timing: Timing = Timing()
    ) {
        self.guest = guest
        self.host = host
        self.machine = machine
        self.plan = plan
        self.grantEnd = grantEnd
        self.connector = connector
        self.emit = emit
        self.timing = timing
    }

    func run() async {
        let reader = ChannelReader(guest, wait: timing.idle)
        defer {
            upstream?.channel.cancel()
            guest.cancel()
        }
        while true {
            let head: ProxyRequestHead
            let framing: BodyFraming
            do {
                guard
                    let read = try await reader.head({ bytes throws(HTTPRefusal) in
                        try HTTPMessageReader.requestHead(bytes).map { (($0.head, $0.framing), $0.consumed) }
                    })
                else {
                    await guest.finish()
                    return
                }
                (head, framing) = read
            } catch let refusal as HTTPRefusal {
                // An HTTP/2 client reads no HTTP/1.1 answer.
                guard refusal.kind != .http2Preface else { return }
                await answer(
                    refusal.status, ProxyStatus.error(.requestError, details: refusal.detail), refusal.detail,
                    version: "HTTP/1.1")
                record(method: "", target: "/", status: refusal.status, outcome: .failed(refusal.detail))
                return
            } catch {
                return
            }
            // A host whose grant went since the connection was admitted is no longer served.
            guard let plan = await plan(), plan.hosts.contains(host) else { return }
            let entries = plan.entries.map { $0.asOf(.now) }
            guard await exchange(head, framing: framing, reader: reader, plan: plan, entries: entries) else {
                await guest.finish()
                return
            }
        }
    }

    // False once the guest's connection is to close.
    private func exchange(
        _ head: ProxyRequestHead, framing: BodyFraming, reader: ChannelReader, plan: ProxyPlan,
        entries: [CredentialPlanEntry]
    ) async -> Bool {
        let upgrade = Self.upgrade(of: head)
        if upgrade == .other || (upgrade == .webSocket && (head.method != "GET" || framing != .none)) {
            let reason = "Only a WebSocket upgrade of a GET without a body is relayed."
            await answer(400, ProxyStatus.error(.upgradeFailed, details: reason), reason, version: head.version)
            record(method: head.method, target: head.target, status: 400, outcome: .failed(reason))
            return false
        }
        let forward: CredentialSubstitution.Forward
        switch CredentialSubstitution.apply(to: head, on: host, entries: entries) {
        case .failure(let refusal):
            await answer(refusal.status, ProxyStatus.refusal(refusal), refusal.reason.sentence, version: head.version)
            record(
                method: head.method, target: head.target, status: refusal.status,
                used: refusal.credential.map { [$0] } ?? [], outcome: .refused(refusal.reason))
            return false
        case .success(let success):
            forward = success
        }
        let cut = ExchangeCut()
        self.cut = cut
        let watch = Task { [grantEnd] in
            guard !forward.used.isEmpty else { return }
            await grantEnd(Set(forward.used))
            if !Task.isCancelled { cut.end() }
        }
        defer {
            watch.cancel()
            cut.finish()
        }
        let service: (channel: any ByteChannel, reader: ChannelReader)
        if let open = upstream {
            service = open
        } else {
            do {
                let channel = try await connector.connect(to: host, policy: plan.policy)
                service = (channel, ChannelReader(channel, wait: timing.read))
                upstream = service
            } catch {
                let failure = error as? UpstreamFailure ?? UpstreamFailure(.destinationUnavailable, "\(error)")
                await answer(
                    502, ProxyStatus.error(failure.type, details: failure.detail), failure.detail, version: head.version
                )
                record(
                    method: head.method, target: forward.head.target, status: 502, used: forward.used,
                    misplaced: forward.misplaced, outcome: .failed(failure.detail))
                return false
            }
        }
        guard cut.sends(on: service.channel) else {
            service.channel.cancel()
            upstream = nil
            await refuseEnded(head, forward)
            return false
        }
        let webSocket = upgrade == .webSocket
        do {
            try await service.channel.write(
                HTTPMessageWriter.upstreamRequest(
                    forward.head, host: host, framing: framing, upgradesToWebSocket: webSocket))
        } catch {
            guard !cut.isEnded else {
                await refuseEnded(head, forward)
                return false
            }
            await answer(
                502, ProxyStatus.error(.destinationUnavailable, details: "The service's connection ended."),
                "The service's connection ended.", version: head.version)
            record(
                method: head.method, target: forward.head.target, status: 502, used: forward.used,
                misplaced: forward.misplaced, outcome: .failed("the service's connection ended"))
            return false
        }
        let pump = BodyPump(from: reader, to: service.channel, framing: framing, finder: PlaceholderFinder(entries))
        let pumping = Task { await pump.run() }
        var outcome = await respond(
            to: head, forward: forward, service: service, pump: pump, webSocket: webSocket)
        outcome.grantEnded = cut.isEnded
        if !pump.isFinished || outcome.grantEnded || outcome.closesService {
            service.channel.cancel()
            upstream = nil
        }
        guard pump.isFinished else {
            pumping.cancel()
            record(head.method, forward, outcome, bodyMisplaced: [], bytesOut: pump.bytes)
            return false
        }
        let sent = await pumping.value
        record(head.method, forward, outcome, bodyMisplaced: sent.misplaced, bytesOut: sent.bytes)
        return !outcome.closesGuest && !outcome.grantEnded && sent.complete
    }

    // MARK: - The response

    private struct Outcome {
        var status: Int
        var redactions = 0
        var bytesIn: UInt64 = 0
        var failure: String?
        var grantEnded = false
        var closesGuest = true
        var closesService = true
    }

    private func respond(
        to request: ProxyRequestHead, forward: CredentialSubstitution.Forward,
        service: (channel: any ByteChannel, reader: ChannelReader), pump: BodyPump, webSocket: Bool
    ) async -> Outcome {
        var outcome = Outcome(status: 502)
        var wroteHead = false
        var head: ProxyResponseHead
        var framing: BodyFraming
        do {
            while true {
                guard
                    let read = try await service.reader.head({ bytes throws(HTTPRefusal) in
                        try HTTPMessageReader.responseHead(bytes, method: request.method).map {
                            (($0.head, $0.framing), $0.consumed)
                        }
                    })
                else {
                    return await fail(
                        &outcome, .responseIncomplete, "The service closed before it answered.", request: request)
                }
                (head, framing) = read
                guard (100..<200).contains(head.status), head.status != 101 else { break }
                // An interim answer goes on to an HTTP/1.1 guest only (RFC 9110 15.2).
                if request.version == "HTTP/1.1" {
                    var scanner = ValueScanner(forward.responsePatterns)
                    let fields = Self.scanned(head.fields, with: &scanner)
                    outcome.redactions += scanner.replacements
                    try await guest.write(
                        HTTPMessageWriter.guestResponse(
                            head, fields: fields, guestVersion: request.version, method: request.method,
                            hasBody: false, closes: false, proxyStatus: nil))
                }
            }
        } catch let refusal as HTTPRefusal {
            let type: ProxyStatus.ErrorType = refusal.kind == .unsupportedCoding ? .transferCoding : .protocolError
            return await fail(&outcome, type, refusal.detail, request: request)
        } catch {
            return await fail(&outcome, .responseIncomplete, "The service did not answer.", request: request)
        }
        outcome.status = head.status
        if head.status == 101 {
            guard webSocket, Self.upgradesToWebSocket(head), head.values(of: "Sec-WebSocket-Extensions").isEmpty
            else {
                return await fail(
                    &outcome, .upgradeFailed, "The service switched protocols as it was not asked to.",
                    request: request)
            }
        }
        // None was asked for, so a part comes on the service's own account.
        if framing != .none, !forward.responsePatterns.isEmpty, [206, 226].contains(head.status) {
            return await fail(
                &outcome, .protocolError, "The service answered with a part of a whole, which the proxy cannot scan.",
                request: request)
        }
        // The coding's name stays out of the answer, as the service chose it.
        if framing != .none,
            head.values(of: "Content-Encoding").flatMap(Self.codings).contains(where: { $0 != "identity" })
        {
            return await fail(
                &outcome, .contentCoding, "The service answered in a content coding, which the proxy cannot scan.",
                request: request)
        }
        // A service answers once it read the body, which the pump may still be finishing; one that answered early
        // ends the guest's connection after its answer.
        _ = await pump.finished(within: Self.bodyGrace)
        var scanner = ValueScanner(forward.responsePatterns)
        // The proxy asks for no parts, so it doesn't offer them (RFC 9110 14.3).
        let offered =
            forward.responsePatterns.isEmpty ? head.fields : head.fields.filter { !$0.isNamed("Accept-Ranges") }
        let fields = Self.scanned(offered, with: &scanner)
        outcome.redactions += scanner.replacements
        let guestCloses =
            request.version == "HTTP/1.0" || Self.asksToClose(request.fields) || !pump.isFinished
        let misplaced =
            forward.misplaced
            + pump.misplacedSoFar.map {
                CredentialSubstitution.Misplacement(credential: $0, location: .body)
            }
        guard cut.answers(on: guest) else {
            return await fail(&outcome, .requestDenied, "", request: request)
        }
        do {
            try await guest.write(
                HTTPMessageWriter.guestResponse(
                    head, fields: fields, guestVersion: request.version, method: request.method,
                    hasBody: framing != .none, closes: guestCloses, proxyStatus: ProxyStatus.misplaced(misplaced)))
            wroteHead = true
            if head.status == 101 {
                outcome.redactions += await relayWebSocket(
                    service: service, patterns: forward.responsePatterns, guestReader: pump.reader)
                return outcome
            }
            try await relayBody(
                framing, from: service.reader, patterns: forward.responsePatterns, request: request, outcome: &outcome)
        } catch {
            outcome.failure = wroteHead ? "the response was cut" : "the guest's connection ended"
            return outcome
        }
        outcome.closesGuest = guestCloses
        outcome.closesService =
            framing == .close || head.version != "HTTP/1.1" || Self.asksToClose(head.fields)
        return outcome
    }

    private func relayBody(
        _ framing: BodyFraming, from reader: ChannelReader, patterns: [CredentialSubstitution.ResponsePattern],
        request: ProxyRequestHead, outcome: inout Outcome
    ) async throws {
        let chunked = request.version == "HTTP/1.1"
        var scanner = ValueScanner(patterns)
        func send(_ bytes: [UInt8]) async throws {
            outcome.bytesIn += UInt64(bytes.count)
            let scanned = scanner.feed(bytes)
            try await guest.write(chunked ? HTTPMessageWriter.chunk(scanned) : scanned)
        }
        var trailers: [ProxyField] = []
        switch framing {
        case .none:
            return
        case .length(var remaining):
            while remaining > 0 {
                if reader.isEmpty, try await !reader.fill() {
                    throw HTTPRefusal(.malformed, "The service's body ended early.")
                }
                let bytes = reader.take(Int(min(remaining, UInt64(Int.max))))
                remaining -= UInt64(bytes.count)
                try await send(bytes)
            }
        case .close:
            while true {
                if reader.isEmpty, try await !reader.fill() { break }
                try await send(reader.takeAll())
            }
        case .chunked:
            var decoder = ChunkedDecoder()
            while !decoder.isDone {
                if reader.isEmpty, try await !reader.fill() {
                    throw HTTPRefusal(.malformed, "The service's chunked body ended early.")
                }
                let (events, rest) = try decoder.feed(reader.takeAll()[...])
                reader.replace(with: rest)
                for event in events {
                    switch event {
                    case .data(let bytes): try await send(bytes)
                    case .end(let fields): trailers = fields
                    }
                }
            }
        }
        let rest = scanner.finish()
        outcome.redactions += scanner.replacements
        guard chunked else {
            try await guest.write(rest)
            return
        }
        var trailerScanner = ValueScanner(patterns)
        let scannedTrailers = Self.scanned(trailers, with: &trailerScanner)
        outcome.redactions += trailerScanner.replacements
        try await guest.write(HTTPMessageWriter.chunk(rest) + HTTPMessageWriter.lastChunk(trailers: scannedTrailers))
    }

    // The guest's frames go on as they came; the service's are scanned per message.
    private func relayWebSocket(
        service: (channel: any ByteChannel, reader: ChannelReader), patterns: [CredentialSubstitution.ResponsePattern],
        guestReader: ChannelReader
    ) async -> Int {
        let guest = guest
        let replacements = Mutex(0)
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                do {
                    if !guestReader.isEmpty { try await service.channel.write(guestReader.takeAll()) }
                    while try await guestReader.fill() {
                        try await service.channel.write(guestReader.takeAll())
                    }
                    await service.channel.finish()
                } catch {
                    service.channel.cancel()
                    guest.cancel()
                }
            }
            group.addTask {
                var scanner = WebSocketScanner(patterns: patterns)
                do {
                    if !service.reader.isEmpty { try await guest.write(try scanner.feed(service.reader.takeAll())) }
                    while try await service.reader.fill() {
                        try await guest.write(try scanner.feed(service.reader.takeAll()))
                    }
                    await guest.finish()
                } catch {
                    service.channel.cancel()
                    guest.cancel()
                }
                replacements.withLock { $0 = scanner.replacements }
            }
        }
        return replacements.withLock { $0 }
    }

    private func fail(
        _ outcome: inout Outcome, _ type: ProxyStatus.ErrorType, _ detail: String, request: ProxyRequestHead
    ) async -> Outcome {
        guard !cut.isEnded else {
            outcome.status = Self.ended.status
            await answer(
                Self.ended.status, ProxyStatus.refusal(Self.ended), Self.ended.reason.sentence, version: request.version
            )
            return outcome
        }
        outcome.status = 502
        outcome.failure = detail
        await answer(502, ProxyStatus.error(type, details: detail), detail, version: request.version)
        return outcome
    }

    // What an ended grant's placeholder gets, for one that ended before the service answered.
    private static let ended = CredentialSubstitution.Refusal(403, .grantEnded)

    private func refuseEnded(_ head: ProxyRequestHead, _ forward: CredentialSubstitution.Forward) async {
        await answer(
            Self.ended.status, ProxyStatus.refusal(Self.ended), Self.ended.reason.sentence, version: head.version)
        record(
            method: head.method, target: forward.head.target, status: Self.ended.status, used: forward.used,
            misplaced: forward.misplaced, outcome: .refused(.grantEnded))
    }

    static let bodyGrace = Duration.seconds(2)

    // MARK: - Helpers

    private func answer(_ status: Int, _ proxyStatus: String, _ reason: String, version: String) async {
        try? await guest.write(
            HTTPMessageWriter.refusal(status: status, proxyStatus: proxyStatus, reason: reason, version: version))
        await guest.finish()
    }

    private func record(
        _ method: String, _ forward: CredentialSubstitution.Forward, _ outcome: Outcome, bodyMisplaced: [CredentialID],
        bytesOut: UInt64
    ) {
        let misplaced =
            forward.misplaced
            + bodyMisplaced.map {
                CredentialSubstitution.Misplacement(credential: $0, location: .body)
            }
        record(
            method: method, target: forward.head.target, status: outcome.status, used: forward.used,
            misplaced: misplaced, bytesOut: bytesOut, bytesIn: outcome.bytesIn, redactions: outcome.redactions,
            outcome: outcome.grantEnded
                ? .refused(.grantEnded) : outcome.failure.map(CredentialExchange.Outcome.failed) ?? .forwarded)
    }

    private func record(
        method: String, target: String, status: Int, used: [CredentialID] = [],
        misplaced: [CredentialSubstitution.Misplacement] = [], bytesOut: UInt64 = 0, bytesIn: UInt64 = 0,
        redactions: Int = 0, outcome: CredentialExchange.Outcome
    ) {
        emit(
            CredentialExchange(
                machine: machine, host: host, method: method, path: Self.path(of: target), status: status, used: used,
                misplaced: misplaced, bytesOut: bytesOut, bytesIn: bytesIn, redactions: redactions, outcome: outcome))
    }

    // The target's path alone: an absolute one's authority and every query go.
    static func path(of target: String) -> String {
        switch RequestTarget(target) {
        case .origin(let path, _): path
        case .absolute(_, _, let path, _): path.isEmpty ? "/" : path
        case .asterisk: "*"
        case .authority, nil: "/"
        }
    }

    enum Upgrade: Hashable {
        case none
        case webSocket
        case other
    }

    static func upgrade(of head: ProxyRequestHead) -> Upgrade {
        let upgrades = head.fields.filter { $0.isNamed("Upgrade") }
        guard !upgrades.isEmpty else { return .none }
        let tokens = upgrades.flatMap { codings($0.value) }
        let connection = head.fields.filter { $0.isNamed("Connection") }.flatMap { codings($0.value) }
        return tokens == ["websocket"] && connection.contains("upgrade") ? .webSocket : .other
    }

    static func upgradesToWebSocket(_ head: ProxyResponseHead) -> Bool {
        head.values(of: "Upgrade").flatMap(codings) == ["websocket"]
    }

    static func asksToClose(_ fields: [ProxyField]) -> Bool {
        fields.filter { $0.isNamed("Connection") }.flatMap { codings($0.value) }.contains("close")
    }

    // A comma-separated list's members, lower-case.
    static func codings(_ value: [UInt8]) -> [String] {
        String(decoding: value, as: UTF8.self).split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }.filter { !$0.isEmpty }
    }

    static func scanned(_ fields: [ProxyField], with scanner: inout ValueScanner) -> [ProxyField] {
        fields.map { ProxyField(name: $0.name, value: scanner.whole($0.value)) }
    }
}

// Ends an exchange at once when a grant it used does: the service's connection, and the guest's too once its answer
// began. Before that the guest is still to be told why.
final class ExchangeCut: Sendable {
    private struct State {
        var ended = false
        var finished = false
        var channels: [any ByteChannel] = []
    }

    private let state = Mutex(State())

    var isEnded: Bool { state.withLock { $0.ended } }

    // False when the grant ended before the value went.
    func sends(on service: any ByteChannel) -> Bool { add(service) }

    // False when the grant ended before the answer began.
    func answers(on guest: any ByteChannel) -> Bool { add(guest) }

    private func add(_ channel: any ByteChannel) -> Bool {
        state.withLock { state in
            guard !state.ended else { return false }
            state.channels.append(channel)
            return true
        }
    }

    func end() {
        let channels = state.withLock { state -> [any ByteChannel] in
            guard !state.finished else { return [] }
            state.ended = true
            return state.channels
        }
        for channel in channels { channel.cancel() }
    }

    // The exchange is over: its channels may carry the next one.
    func finish() {
        state.withLock { state in
            state.finished = true
            state.channels = []
        }
    }
}

// A request's body from the guest to the service in its own framing, its bytes read for placeholders on the way.
final class BodyPump: @unchecked Sendable {
    struct Sent: Sendable {
        var bytes: UInt64
        var misplaced: [CredentialID]
        var complete: Bool
    }

    private struct State {
        var finished = false
        var bytes: UInt64 = 0
        var found: [CredentialID] = []
        var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    }

    let reader: ChannelReader
    private let channel: any ByteChannel
    private let framing: BodyFraming
    private let state = Mutex(State())
    private var finder: PlaceholderFinder

    init(from reader: ChannelReader, to channel: any ByteChannel, framing: BodyFraming, finder: PlaceholderFinder) {
        self.reader = reader
        self.channel = channel
        self.framing = framing
        self.finder = finder
        if framing == .none {
            state.withLock { $0.finished = true }
        }
    }

    var isFinished: Bool { state.withLock { $0.finished } }
    var bytes: UInt64 { state.withLock { $0.bytes } }
    var misplacedSoFar: [CredentialID] { state.withLock { $0.found } }

    func run() async -> Sent {
        guard framing != .none else { return Sent(bytes: 0, misplaced: [], complete: true) }
        var complete = false
        do {
            try await pump()
            complete = true
        } catch {
            channel.cancel()
        }
        let found = finder.finish()
        let (sent, waiters) = state.withLock { state in
            state.finished = true
            state.found = found
            defer { state.waiters = [:] }
            return (Sent(bytes: state.bytes, misplaced: found, complete: complete), Array(state.waiters.values))
        }
        for waiter in waiters { waiter.resume(returning: true) }
        return sent
    }

    // True once the body went whole, or failed; false when `limit` passed first.
    func finished(within limit: Duration) async -> Bool {
        let id = UUID()
        return await withCheckedContinuation { continuation in
            let done = state.withLock { state -> Bool in
                guard !state.finished else { return true }
                state.waiters[id] = continuation
                return false
            }
            guard !done else { return continuation.resume(returning: true) }
            Task { [weak self] in
                try? await Task.sleep(for: limit)
                self?.state.withLock { $0.waiters.removeValue(forKey: id) }?.resume(returning: false)
            }
        }
    }

    private func pump() async throws {
        switch framing {
        case .none, .close:
            return
        case .length(var remaining):
            while remaining > 0 {
                if reader.isEmpty, try await !reader.fill() { throw ChannelClosed() }
                let bytes = reader.take(Int(min(remaining, UInt64(Int.max))))
                remaining -= UInt64(bytes.count)
                try await forward(bytes, raw: bytes)
            }
        case .chunked:
            var decoder = ChunkedDecoder()
            while !decoder.isDone {
                if reader.isEmpty, try await !reader.fill() { throw ChannelClosed() }
                let (events, rest) = try decoder.feed(reader.takeAll()[...])
                reader.replace(with: rest)
                for event in events {
                    switch event {
                    case .data(let bytes):
                        try await forward(bytes, raw: HTTPMessageWriter.chunk(bytes))
                    case .end(let trailers):
                        for field in trailers { finder.feed(field.value + [0]) }
                        try await channel.write(HTTPMessageWriter.lastChunk(trailers: trailers))
                    }
                }
            }
        }
    }

    private func forward(_ bytes: [UInt8], raw: [UInt8]) async throws {
        finder.feed(bytes)
        state.withLock { $0.bytes += UInt64(bytes.count) }
        try await channel.write(raw)
    }
}
