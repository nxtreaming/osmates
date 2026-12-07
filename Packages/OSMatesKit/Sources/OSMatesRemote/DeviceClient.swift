import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import os

// What a dial reached: the host's WebSocket and the key TLS saw it with.
public struct DeviceConnection: Sendable {
    public var channel: any DeviceChannel
    public var hostSPKI: Data

    public init(channel: any DeviceChannel, hostSPKI: Data) {
        self.channel = channel
        self.hostSPKI = hostSPKI
    }
}

// The app or command line reads only what this helper parsed and wrote again (ADR-0151 point 5).
public struct DeviceDialing: Sendable {
    public struct Timing: Sendable {
        // The host's first message on a route, as the host waits for the other Mac's.
        public var message: Duration
        // The host's pairing window, within which the person types the code there, and the confirmation here.
        public var confirmation: Duration
        public var clock: any Clock<Duration>

        public init(
            message: Duration = .seconds(10), confirmation: Duration = .seconds(PairingWindow.length),
            clock: any Clock<Duration> = ContinuousClock()
        ) {
            self.message = message
            self.confirmation = confirmation
            self.clock = clock
        }
    }

    public var name: String
    public var spki: Data
    public var service: any RemoteDeviceHelperService
    public var connect: @Sendable (RemoteDial) async throws -> DeviceConnection
    // This end of the socket pair, as lines of at most the limit's bytes.
    public var lines: @Sendable (FileHandle, _ limit: Int) -> any LineChannel
    // This end of a view's socket pair, as view messages (ADR-0174).
    public var viewChannel: (@Sendable (FileHandle) -> any ViewChannel)?
    public var timing: Timing
    public var now: @Sendable () -> Date

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "remote")

    public init(
        name: String, spki: Data, service: any RemoteDeviceHelperService,
        connect: @escaping @Sendable (RemoteDial) async throws -> DeviceConnection,
        lines: @escaping @Sendable (FileHandle, _ limit: Int) -> any LineChannel,
        viewChannel: (@Sendable (FileHandle) -> any ViewChannel)? = nil, timing: Timing = Timing(),
        now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.name = name
        self.spki = spki
        self.service = service
        self.connect = connect
        self.lines = lines
        self.viewChannel = viewChannel
        self.timing = timing
        self.now = now
    }

    // `answering` runs before the socket goes to osmatesd, whose state then drops the dial.
    public func dial(_ dial: RemoteDial, answering: @escaping @Sendable () async -> Void = {}) async {
        let connection: DeviceConnection
        do {
            connection = try await connect(dial)
        } catch {
            await fail(dial, Self.refusal(of: error, mac: dial.name ?? dial.address))
            return
        }
        guard !Task.isCancelled else { return await connection.channel.close(nil) }
        let reader = StreamReader(connection.channel)
        switch dial.route {
        case .pair: await pair(dial, connection, reader: reader, answering: answering)
        case .events: await events(dial, connection.channel, reader: reader, answering: answering)
        case .mcp(let hello): await mcp(dial, hello, connection.channel, reader: reader, answering: answering)
        case .view: await view(dial, connection.channel, reader: reader, answering: answering)
        }
    }

    private func fail(_ dial: RemoteDial, _ refusal: DeviceRefusal) async {
        Self.logger.notice(
            "The dial to \(dial.address, privacy: .public) failed: \(refusal.message, privacy: .public)")
        try? await service.dialed(dial.id, .failed(refusal), socket: nil)
    }

    // The socket goes to osmatesd, which hands it on; this end stays here. Nil when osmatesd no longer waits for it.
    private func hand(
        _ dial: RemoteDial, session: RemoteSessionID?, limit: Int, answering: @Sendable () async -> Void
    ) async -> (any LineChannel)? {
        await handSocket(dial, session: session, answering: answering).map { lines($0, limit) }
    }

    private func handSocket(
        _ dial: RemoteDial, session: RemoteSessionID?, answering: @Sendable () async -> Void
    ) async -> FileHandle? {
        guard let (local, handed) = Self.socketPair() else {
            await fail(
                dial,
                DeviceRefusal(code: ServiceError.EncodedCase.remoteUnavailable.rawValue, message: "no socket pair"))
            return nil
        }
        await answering()
        do {
            try await service.dialed(dial.id, .connected(session: session), socket: handed)
        } catch {
            return nil
        }
        try? handed.close()
        return local
    }

    // The host's first message on a route; nil once the wait passed, the connection ended or the dial was cancelled.
    private func opening<Message>(_ reader: StreamReader, _ parse: (Data) throws -> Message) async -> Message? {
        await reader.next(within: timing.message, on: timing.clock).flatMap { try? parse($0) }
    }

    static func silent(_ host: String) -> DeviceRefusal {
        DeviceRefusal(
            code: ServiceError.EncodedCase.remoteUnavailable.rawValue,
            message: "\(host) closed the connection or didn't answer in time")
    }

    // AF_UNIX stream sockets, each closed with its FileHandle and not passed to a child.
    static func socketPair() -> (FileHandle, FileHandle)? {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { return nil }
        for descriptor in descriptors {
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        }
        return (
            FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true),
            FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        )
    }

    // A refusal names the Mac to update by which of the two speaks the older version.
    func mismatch(_ refusal: DeviceRefusal, host: String) -> DeviceRefusal {
        guard refusal.code == ServiceError.EncodedCase.deviceProtocolMismatch.rawValue else { return refusal }
        let update = (refusal.version ?? 0) > DeviceProtocol.version ? "this Mac (\(name))" : host
        return DeviceRefusal(code: refusal.code, message: update, version: refusal.version)
    }

    static func refusal(of error: any Error, mac: String) -> DeviceRefusal {
        if let error = error as? DeviceDialFailure {
            switch error {
            case .keyChanged:
                return DeviceRefusal(
                    code: ServiceError.EncodedCase.deviceNotAllowed.rawValue,
                    message: "\(mac) answered with a key this Mac didn't pair with; pair the two Macs again")
            case .unreachable(let reason):
                return DeviceRefusal(
                    code: ServiceError.EncodedCase.remoteUnavailable.rawValue,
                    message: "\(mac) didn't answer on port \(DeviceProtocol.port): \(reason)")
            }
        }
        return DeviceRefusal(
            code: ServiceError.EncodedCase.remoteUnavailable.rawValue,
            message: "\(mac) couldn't be reached: \(error)")
    }

    // MARK: - /v1/pair

    // The person's socket closing, as when the sheet closes, ends any wait for the host.
    private func pair(
        _ dial: RemoteDial, _ connection: DeviceConnection, reader: StreamReader,
        answering: @Sendable () async -> Void
    ) async {
        let channel = connection.channel
        guard let local = await hand(dial, session: nil, limit: DeviceProtocol.maximumFrame, answering: answering)
        else {
            return await channel.close(nil)
        }
        let person = StreamReader(local.lines)
        // The person's confirmation, or nil once the person gave up; read once, after the host said it paired.
        let confirming = Task { await person.next() }
        defer {
            confirming.cancel()
            local.close()
        }
        func failed(_ progress: PairingProgress) async {
            await local.send(DeviceFrames.encode(progress))
            await channel.close(nil)
        }
        // The host's next frame within the limit; nil also once the person gave up or the dial was cancelled.
        func fromHost(within limit: Duration) async -> Data? {
            let reading = Task { [clock = timing.clock] in await reader.next(within: limit, on: clock) }
            let raced = await withTaskCancellationHandler {
                await race(reading, confirming)
            } onCancel: {
                reading.cancel()
            }
            guard case .first(let frame) = raced else { return nil }
            return frame
        }
        let nonce = PairingNonce.make()
        await channel.send(DeviceFrames.encode(PairingMessage.hello(name: name, commitment: nonce.commitment)))
        guard let first = await fromHost(within: timing.message) else {
            return await failed(.failed("\(dial.address) closed the connection or didn't answer in time."))
        }
        let host: String
        switch try? DeviceFrames.pairing(first) {
        case .nonce(let hostNonce, let hostName)?:
            host = hostName
            await channel.send(DeviceFrames.encode(PairingMessage.reveal(nonce)))
            let code = PairingCode.make(
                hostSPKI: connection.hostSPKI, clientSPKI: spki, clientNonce: nonce, hostNonce: hostNonce)
            await local.send(
                DeviceFrames.encode(
                    PairingProgress.code(code, host: host, fingerprint: DeviceFingerprint(spki: connection.hostSPKI))))
        case .refused(let refusal)?:
            return await failed(.refused(mismatch(refusal, host: dial.address)))
        default:
            return await failed(.failed("\(dial.address) sent what the device protocol doesn't take."))
        }
        // The host answers once the person typed the code there, or refuses when its window ends.
        let answer = await fromHost(within: timing.confirmation + timing.message).flatMap {
            try? DeviceFrames.pairing($0)
        }
        guard case .paired(let named)? = answer else {
            if case .refused(let refusal)? = answer {
                return await failed(.refused(mismatch(refusal, host: host)))
            }
            return await failed(.failed("The pairing ended before the code was typed on \(host)."))
        }
        await local.send(DeviceFrames.encode(PairingProgress.hostPaired(host: host, as: named)))
        let deciding = Task { [confirmation = timing.confirmation, clock = timing.clock] in
            try? await clock.sleep(for: confirmation)
        }
        let decided = await withTaskCancellationHandler {
            await race(confirming, deciding)
        } onCancel: {
            deciding.cancel()
        }
        deciding.cancel()
        var keep = false
        if case .first(let line?) = decided, case .keep(let kept)? = try? DeviceFrames.progress(line) {
            keep = kept
        }
        await channel.send(DeviceFrames.encode(PairingMessage.kept(keep)))
        await channel.close(nil)
        guard keep else {
            await local.send(DeviceFrames.encode(PairingProgress.failed("The pairing wasn't kept.")))
            return
        }
        do {
            let kept = try await service.rememberRemoteMac(
                RemoteMac(
                    name: host, fingerprint: DeviceFingerprint(spki: connection.hostSPKI), address: dial.address,
                    pairedAt: now()))
            await local.send(DeviceFrames.encode(PairingProgress.kept(kept)))
        } catch {
            await local.send(DeviceFrames.encode(PairingProgress.failed("osmatesd didn't keep the pairing: \(error)")))
        }
    }

    // MARK: - /v1/events

    // Every event and answer is parsed here and written again: the app reads only this helper's.
    private func events(
        _ dial: RemoteDial, _ channel: any DeviceChannel, reader: StreamReader, answering: @Sendable () async -> Void
    ) async {
        let host = dial.name ?? dial.address
        guard let opened = await opening(reader, DeviceFrames.event) else {
            await channel.close(nil)
            return await fail(dial, Self.silent(host))
        }
        if case .refused(let refusal) = opened {
            await channel.close(nil)
            return await fail(dial, mismatch(refusal, host: host))
        }
        guard case .opened = opened,
            let local = await hand(dial, session: nil, limit: DeviceProtocol.maximumFrame, answering: answering)
        else { return await channel.close(nil) }
        await local.send(DeviceFrames.encode(opened))
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                while let frame = await reader.next() {
                    guard let event = try? DeviceFrames.event(frame) else { return }
                    guard await local.send(DeviceFrames.encode(event)) else { return }
                }
            }
            group.addTask {
                for await line in local.lines {
                    guard let request = try? DeviceFrames.eventRequest(line) else { return }
                    await channel.send(DeviceFrames.encode(request))
                }
            }
            await group.next()
            group.cancelAll()
        }
        await channel.close(nil)
        local.close()
    }

    // MARK: - /v1/view

    // The host's opening, then its view messages to the app and the app's to the host, each parsed here first. A
    // cancel is this helper draining or exiting, which ends the view.
    private func view(
        _ dial: RemoteDial, _ channel: any DeviceChannel, reader: StreamReader, answering: @Sendable () async -> Void
    ) async {
        let host = dial.name ?? dial.address
        guard let opened = await opening(reader, DeviceFrames.viewControl) else {
            await channel.close(nil)
            return await fail(dial, Self.silent(host))
        }
        if case .refused(let refusal) = opened {
            await channel.close(nil)
            return await fail(dial, mismatch(refusal, host: host))
        }
        guard let viewChannel else {
            await channel.close(nil)
            return await fail(
                dial,
                DeviceRefusal(
                    code: ServiceError.EncodedCase.remoteUnavailable.rawValue, message: "this helper opens no views"))
        }
        guard let socket = await handSocket(dial, session: nil, answering: answering) else {
            return await channel.close(nil)
        }
        // A cancel is this helper draining or exiting.
        await ViewRelay().dialed(channel, reader: reader, app: viewChannel(socket)) {
            if Task.isCancelled {
                await channel.leave()
            } else {
                await channel.close(nil)
            }
        }
    }

    // MARK: - /v1/mcp

    // The command's input ending closes the connection as done; its session's last answers still come.
    private func mcp(
        _ dial: RemoteDial, _ hello: DeviceMCPHello, _ channel: any DeviceChannel, reader: StreamReader,
        answering: @Sendable () async -> Void
    ) async {
        let host = dial.name ?? dial.address
        // A cancel is this helper draining or exiting: the host keeps the session for the next one.
        func end() async {
            if Task.isCancelled {
                await channel.leave()
            } else {
                await channel.close(nil)
            }
        }
        await channel.send(DeviceFrames.encode(DeviceMCPControl.open(hello)))
        guard let control = await opening(reader, DeviceFrames.mcpControl) else {
            await end()
            return await fail(dial, Self.silent(host))
        }
        let session: RemoteSessionID
        switch control {
        case .opened(let id, _):
            session = id
        case .refused(let refusal):
            await channel.close(nil)
            return await fail(dial, mismatch(refusal, host: host))
        case .open:
            await channel.close(nil)
            return await fail(
                dial,
                DeviceRefusal(
                    code: ServiceError.EncodedCase.remoteUnavailable.rawValue,
                    message: "\(host) sent what the device protocol doesn't take"))
        }
        guard let local = await hand(dial, session: session, limit: DeviceProtocol.maximumLine, answering: answering)
        else {
            return await end()
        }
        let writing = Task {
            for await line in local.lines {
                guard DeviceFrames.isMCPLine(line) else { break }
                await channel.send(line)
            }
            guard !Task.isCancelled else { return }
            await channel.close(nil, waiting: .seconds(30 * 60))
        }
        while let frame = await reader.next() {
            guard DeviceFrames.isMCPLine(frame), await local.send(frame) else { break }
        }
        writing.cancel()
        local.close()
        await end()
    }
}

// Why a dial did not reach the host's WebSocket.
public enum DeviceDialFailure: Error, Hashable, Sendable {
    // TLS refused the host's key against the pin.
    case keyChanged
    case unreachable(String)
}
