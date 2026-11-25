import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesPlatform
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesRemote

// `/v1/view` on the Device listener, and the viewing Mac's dial that hands the view to the app: every message parsed
// before it goes on, the device's bytes bounded on their way to the worker (ADR-0174 point 1).
@Suite(.timeLimit(.minutes(1))) struct ViewRelayTests {
    let hostSPKI = DeviceProtocolTests.spki()
    let clientSPKI = DeviceProtocolTests.spki()
    let laptop: PairedMac
    let host: FakeRemoteDeviceHelper
    let views = FakeRemoteViewOpener()
    let trust = DeviceTrust()
    let dialer: DeviceDialer

    init() {
        laptop = PairedMac(
            id: RemoteDeviceID("mac-0123456789ab")!, name: "Laptop", fingerprint: DeviceFingerprint(spki: clientSPKI),
            pairedAt: .now)
        host = FakeRemoteDeviceHelper(paired: [laptop])
        dialer = DeviceDialer(security: .plain(host: hostSPKI))
    }

    func listen(paired: [PairedMac]? = nil) async throws -> DeviceListener {
        let side = DeviceHost(
            name: "Studio", spki: hostSPKI, service: host, requests: host,
            sessions: DeviceMCPSessions(
                opener: FakeRemoteSessionOpener(profile: .full),
                makeServer: MCPEndpoint.sessionServer(version: "1.0", recognizer: FakeTextRecognizer())),
            trust: trust, views: views, viewChannel: { ViewSocket($0) })
        let clientSPKI = clientSPKI
        return try await DeviceListener(
            port: 0, security: .plain(peer: { _ in clientSPKI }), host: side, advertises: false,
            state: RemoteHelperState(sequence: 1, settings: RemoteSettings(network: true), paired: paired ?? [laptop]),
            admits: { _ in true })
    }

    func dial(_ listener: DeviceListener, machine: String = "dev") async throws -> (StreamReader, DeviceConnection) {
        let connection = try await dialer.connect(
            RemoteDial(address: "127.0.0.1:\(listener.port)", pin: nil, mac: nil, route: .view(machine: machine)))
        return (StreamReader(connection.channel), connection)
    }

    func eventually(within limit: Duration = .seconds(10), _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + limit
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    static let frame = ViewMessage.frame(
        ViewFrame(
            sequence: 1, epoch: DisplayEpoch(rawValue: 7), display: ViewPixels(width: 1280, height: 800),
            mode: ViewPixels(width: 1280, height: 800), isKeyFrame: true, data: Data([0, 0, 0, 1, 0x65])))

    @Test func aPairedMacsViewOpensAndCarriesMessagesBothWays() async throws {
        let listener = try await listen()
        let (reader, connection) = try await dial(listener)

        #expect(try DeviceFrames.viewControl(try #require(await reader.next())) == .opened(host: "Studio"))
        #expect(views.opened.map(\.0) == ["dev"] && views.opened.map(\.1) == [laptop.id])
        let worker = ViewSocket(try #require(views.workers.first))
        var fromDevice = worker.messages.makeAsyncIterator()
        await connection.channel.send(binary: ViewMessage.ack(sequence: 1, dropped: false).encoded)
        #expect(
            try ViewMessage.decode(try #require(await fromDevice.next()), from: .toWorker)
                == .ack(sequence: 1, dropped: false))
        #expect(await worker.writeAll(Self.frame.encoded))
        #expect(try ViewMessage.decode(try #require(await reader.next()), from: .toViewer) == Self.frame)
        try await eventually { host.connections.contains { $0.1 == .view && $0.2 } }

        await connection.channel.close(nil)
        try await eventually { host.connections.contains { $0.1 == .view && !$0.2 } }
        await listener.close()
    }

    @Test func aMessageTheViewDoesNotTakeEndsItAsMalformed() async throws {
        let listener = try await listen()
        let (reader, connection) = try await dial(listener)
        _ = await reader.next()
        let worker = ViewSocket(try #require(views.workers.first))

        // A frame goes toward the viewer only.
        await connection.channel.send(binary: Self.frame.encoded)

        #expect(try ViewMessage.decode(try #require(await reader.next()), from: .toViewer) == .ended(.malformed))
        var messages = worker.messages.makeAsyncIterator()
        #expect(await messages.next() == nil, "the worker's socket closes, and the worker ends the view")
        await listener.close()
    }

    // The listener closes an unpaired Mac's connections; an open view says first that the Mac may no longer view.
    @Test func anUnpairingEndsAnOpenViewAsNoLongerAllowed() async throws {
        let listener = try await listen()
        let (reader, _) = try await dial(listener)
        #expect(try DeviceFrames.viewControl(try #require(await reader.next())) == .opened(host: "Studio"))
        let worker = ViewSocket(try #require(views.workers.first))

        listener.update(RemoteHelperState(sequence: 2, settings: RemoteSettings(network: true), paired: []))

        #expect(try ViewMessage.decode(try #require(await reader.next()), from: .toViewer) == .ended(.notAllowed))
        #expect(await reader.next() == nil)
        var messages = worker.messages.makeAsyncIterator()
        #expect(await messages.next() == nil, "the worker's socket closes, and the worker ends the view")
        await listener.close()
    }

    @Test func aRefusedViewSaysWhyAsAViewsReason() async throws {
        let listener = try await listen()
        views.refuse(with: .remoteViewUnavailable(machine: "dev", reason: .tooManyViews))
        let (reader, _) = try await dial(listener)

        guard case .refused(let refusal)? = try? DeviceFrames.viewControl(try #require(await reader.next())) else {
            Issue.record("no refusal")
            return
        }
        #expect(ServiceError(refusal) == .remoteViewUnavailable(machine: "dev", reason: .tooManyViews))
        await listener.close()
    }

    @Test func anUnpairedMacOrAViewWithoutAMachineIsRefused() async throws {
        let listener = try await listen(paired: [])
        let (reader, _) = try await dial(listener)
        guard case .refused(let refusal)? = try? DeviceFrames.viewControl(try #require(await reader.next())) else {
            Issue.record("no refusal")
            return
        }
        #expect(refusal.code == ServiceError.EncodedCase.deviceNotAllowed.rawValue)
        #expect(views.opened.isEmpty)
        await listener.close()

        #expect(DeviceProtocol.viewMachine(of: "/v1/view") == nil)
        #expect(DeviceProtocol.viewMachine(of: "/v1/view?machine=dev&machine=other") == nil)
        #expect(DeviceProtocol.viewMachine(of: DeviceProtocol.viewTarget(machine: "my machine")) == "my machine")
    }

    // A worker that takes nothing never holds more than 64 KiB of the device's: the view closes past it.
    @Test func theDevicesBytesPastTheBoundCloseTheView() async throws {
        let listener = try await listen()
        let (reader, connection) = try await dial(listener)
        _ = await reader.next()
        let worker = try #require(views.workers.first)
        var size: Int32 = 4096
        setsockopt(worker.fileDescriptor, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))

        let item = ViewMessage.input(
            ViewInputItem(sequence: 1, after: 0, input: .text(String(repeating: "a", count: 16))))
        for _ in 0..<(4 * ViewRelay.deviceBacklog / item.encoded.count) {
            await connection.channel.send(binary: item.encoded)
        }

        try await eventually { host.connections.contains { $0.1 == .view && !$0.2 } }
        await listener.close()
    }

    @Test func theViewingMacsHelperHandsTheAppOnlyWhatItParsed() async throws {
        let listener = try await listen()
        let dialing = DeviceDialing(
            name: "Laptop", spki: clientSPKI, service: host, connect: dialer.connect,
            lines: { LineSocket($0, limit: $1) }, viewChannel: { ViewSocket($0) })
        let dial = RemoteDial(
            address: "127.0.0.1:\(listener.port)", pin: nil, mac: nil, route: .view(machine: "dev"))
        let running = Task { await dialing.dial(dial) }
        // The dial goes through the system's networking, and says how it ended within its own bounds: 15 s to
        // connect, 15 s to open the WebSocket and 10 s for the host's opening. This waits out those bounds.
        try await eventually(within: .seconds(45)) { host.dialed.count == 1 }
        let handed = try #require(host.dialed.first)
        #expect(handed.outcome == .connected(session: nil))
        let app = ViewSocket(try #require(handed.socket))
        let worker = ViewSocket(try #require(views.workers.first))

        #expect(await worker.writeAll(Self.frame.encoded))
        var toApp = app.messages.makeAsyncIterator()
        #expect(try ViewMessage.decode(try #require(await toApp.next()), from: .toViewer) == Self.frame)
        #expect(await app.writeAll(ViewMessage.keyFrame.encoded))
        var toWorker = worker.messages.makeAsyncIterator()
        #expect(try ViewMessage.decode(try #require(await toWorker.next()), from: .toWorker) == .keyFrame)

        app.close()
        await running.value
        try await eventually { host.connections.contains { $0.1 == .view && !$0.2 } }
        await listener.close()
    }

    // The host speaks first on a view, so its opening can come in the read that brings its 101.
    @Test func anOpeningInTheReadOfTheUpgradeReachesTheDial() async throws {
        let opening = DeviceFrames.encode(DeviceViewControl.opened(host: "Studio"))
        let studio = try UpgradeThenFrame(frame: opening)
        let connection = try await dialer.connect(
            RemoteDial(address: "127.0.0.1:\(studio.port)", pin: nil, mac: nil, route: .view(machine: "dev")))

        #expect(await StreamReader(connection.channel).next(within: .seconds(5)) == opening)
        await connection.channel.leave()
    }
}

// A host that sends its 101 and `frame` in one write, so that both reach the dial in one read.
final class UpgradeThenFrame: Sendable {
    let port: Int
    private let listener: Int32
    private let connection = Shared<Int32?>(nil)

    init(frame: Data) throws {
        precondition(frame.count < 126)
        let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, length) == 0 && Darwin.listen(listener, 1) == 0
                    && getsockname(listener, $0, &length) == 0
            }
        }
        guard bound else {
            close(listener)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        self.listener = listener
        port = Int(UInt16(bigEndian: address.sin_port))
        let connection = connection
        DispatchQueue.global().async { Self.answer(on: listener, keeping: connection, with: frame) }
    }

    deinit {
        close(listener)
        if let connection = connection.withLock({ $0 }) {
            close(connection)
        }
    }

    private static func answer(on listener: Int32, keeping connection: Shared<Int32?>, with frame: Data) {
        let accepted = accept(listener, nil, nil)
        guard accepted >= 0 else { return }
        connection.withLock { $0 = accepted }
        var request = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while request.range(of: Data("\r\n\r\n".utf8)) == nil {
            let count = chunk.withUnsafeMutableBytes { recv(accepted, $0.baseAddress, $0.count, 0) }
            guard count > 0 else { return }
            request.append(contentsOf: chunk[..<count])
        }
        let field = "sec-websocket-key:"
        let key =
            String(decoding: request, as: UTF8.self).components(separatedBy: "\r\n")
            .first { $0.lowercased().hasPrefix(field) }
            .map { $0.dropFirst(field.count).trimmingCharacters(in: .whitespaces) } ?? ""
        let proof = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)))
        var answer = Data(
            ("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                + "Sec-WebSocket-Accept: \(proof.base64EncodedString())\r\n\r\n").utf8)
        answer.append(contentsOf: [0x81, UInt8(frame.count)])
        answer.append(frame)
        _ = answer.withUnsafeBytes { write(accepted, $0.baseAddress, $0.count) }
    }
}
