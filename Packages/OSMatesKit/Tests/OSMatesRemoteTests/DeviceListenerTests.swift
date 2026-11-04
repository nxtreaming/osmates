import CryptoKit
import Foundation
import NIOCore
import NIOEmbedded
import NIOWebSocket
import Network
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesRemote

@Suite(.timeLimit(.minutes(1))) struct DeviceListenerTests {
    let hostSPKI = DeviceProtocolTests.spki()
    let clientSPKI = DeviceProtocolTests.spki()
    let laptop: PairedMac
    let host: FakeRemoteDeviceHelper
    let trust = DeviceTrust()
    let opener = FakeRemoteSessionOpener(profile: .full)
    // Its event loops end with it, and its connections with them.
    let dialer: DeviceDialer

    init() {
        laptop = PairedMac(
            id: RemoteDeviceID("mac-0123456789ab")!, name: "Laptop", fingerprint: DeviceFingerprint(spki: clientSPKI),
            pairedAt: .now)
        host = FakeRemoteDeviceHelper(paired: [laptop])
        dialer = DeviceDialer(security: .plain(host: hostSPKI))
    }

    func listen(paired: [PairedMac], pairingUntil: Date? = nil, messageWait: Duration = .seconds(10)) async throws
        -> DeviceListener
    {
        let side = DeviceHost(
            name: "Studio", spki: hostSPKI, service: host, requests: host,
            sessions: DeviceMCPSessions(
                opener: opener, makeServer: MCPEndpoint.sessionServer(version: "1.0", recognizer: FakeTextRecognizer())),
            trust: trust, machinesEvery: .milliseconds(20), questionsWait: .milliseconds(50), messageWait: messageWait)
        let clientSPKI = clientSPKI
        return try await DeviceListener(
            port: 0, security: .plain(peer: { _ in clientSPKI }), host: side, advertises: false,
            state: RemoteHelperState(
                sequence: 1, settings: RemoteSettings(network: true), paired: paired, pairingUntil: pairingUntil),
            admits: { _ in true })
    }

    func dial(_ listener: DeviceListener, _ route: RemoteDialRoute) async throws -> (StreamReader, DeviceConnection) {
        let connection = try await dialer.connect(
            RemoteDial(address: "127.0.0.1:\(listener.port)", pin: nil, mac: nil, route: route))
        return (StreamReader(connection.channel), connection)
    }

    static let initialize = Data(
        #"{"id":1,"jsonrpc":"2.0","method":"initialize","params":{"capabilities":{},"clientInfo":{"name":"t","version":"1"},"protocolVersion":"2025-06-18"}}"#
            .utf8)

    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    @Test func eachRouteUpgradesAndCarriesFramesBothWays() async throws {
        let listener = try await listen(paired: [laptop], pairingUntil: .now.addingTimeInterval(300))

        let (events, eventsConnection) = try await dial(listener, .events)
        #expect(try DeviceFrames.event(try #require(await events.next())) == .opened(host: "Studio"))
        let id = ApprovalID()
        await eventsConnection.channel.send(DeviceFrames.encode(DeviceEventRequest.answer(id, .deny)))
        var answered = false
        while !answered, let frame = await events.next() {
            if case .answered(id, nil)? = try? DeviceFrames.event(frame) { answered = true }
        }
        #expect(answered && host.answers.map(\.0) == [id])

        let hello = DeviceMCPHello(client: AgentClient(key: "cdhash:ab", kind: .adHoc, name: "agent"), profile: .full)
        let (mcp, mcpConnection) = try await dial(listener, .mcp(hello))
        await mcpConnection.channel.send(DeviceFrames.encode(DeviceMCPControl.open(hello)))
        guard case .opened? = try? DeviceFrames.mcpControl(try #require(await mcp.next())) else {
            Issue.record("no session")
            return
        }
        await mcpConnection.channel.send(Self.initialize)
        let answer = try #require(await mcp.next())
        #expect((try JSONSerialization.jsonObject(with: answer) as? [String: Any])?["id"] as? Int == 1)

        let (pair, pairConnection) = try await dial(listener, .pair)
        let nonce = PairingNonce.make()
        await pairConnection.channel.send(
            DeviceFrames.encode(PairingMessage.hello(name: "Laptop", commitment: nonce.commitment)))
        guard case .nonce(_, let name)? = try? DeviceFrames.pairing(try #require(await pair.next())) else {
            Issue.record("no nonce")
            return
        }
        #expect(name == "Studio")

        await eventsConnection.channel.close(nil)
        await mcpConnection.channel.close(nil)
        await pairConnection.channel.close(nil)
        await listener.close()
    }

    // On a real connection, 1001 from a helper that goes cuts the host's session and 1000 ends it.
    @Test func goingAwayCutsTheSessionAndDoneEndsIt() async throws {
        let listener = try await listen(paired: [laptop])
        let hello = DeviceMCPHello(client: AgentClient(key: "cdhash:ab", kind: .adHoc, name: "agent"), profile: .full)
        let (mcp, connection) = try await dial(listener, .mcp(hello))
        await connection.channel.send(DeviceFrames.encode(DeviceMCPControl.open(hello)))
        guard case .opened(let session, _)? = try? DeviceFrames.mcpControl(try #require(await mcp.next())) else {
            Issue.record("no session")
            return
        }
        await connection.channel.leave()
        try await eventually { host.connections.contains { $0.1 == .mcp && !$0.2 } }
        #expect(opener.ended.isEmpty, "cut, not ended")

        var again = hello
        again.resuming = session
        let (back, resumed) = try await dial(listener, .mcp(again))
        await resumed.channel.send(DeviceFrames.encode(DeviceMCPControl.open(again)))
        let reopened = try DeviceFrames.mcpControl(try #require(await back.next()))
        #expect(reopened == .opened(session: session, host: "Studio") && opener.opened.count == 1)
        await resumed.channel.close(nil)
        try await eventually { opener.ended == [session] }
        await listener.close()
    }

    @Test func whatIsNoRouteGets404() async throws {
        let listener = try await listen(paired: [laptop])
        let url = try #require(URL(string: "http://127.0.0.1:\(listener.port)/v1/other"))
        let (_, response) = try await URLSession.shared.data(from: url)
        #expect((response as? HTTPURLResponse)?.statusCode == 404)
        await listener.close()
    }

    @Test func aPairingConnectionClosesAtItsDeadlineOrTheWindowsEnd() async throws {
        let until = Date.now.addingTimeInterval(300)
        let listener = try await listen(paired: [], pairingUntil: until, messageWait: .milliseconds(200))
        let (silent, _) = try await dial(listener, .pair)
        #expect(await silent.next() == nil, "no hello within the deadline")

        let (waiting, connection) = try await dial(listener, .pair)
        let nonce = PairingNonce.make()
        await connection.channel.send(
            DeviceFrames.encode(PairingMessage.hello(name: "Laptop", commitment: nonce.commitment)))
        _ = await waiting.next()
        await connection.channel.send(DeviceFrames.encode(PairingMessage.reveal(nonce)))
        try await eventually { !host.asks.isEmpty }
        listener.update(RemoteHelperState(sequence: 2, settings: RemoteSettings(network: true), pairingUntil: until))
        try await eventually { listener.connectionCount == 1 }
        listener.update(RemoteHelperState(sequence: 3, settings: RemoteSettings(network: true)))
        #expect(await waiting.next() == nil, "the window ended")
        try await eventually { host.askEnded == [DeviceFingerprint(spki: clientSPKI)] }
        await listener.close()
    }

    @Test func framesRFC6455ForbidsCloseTheConnectionWithAProtocolError() throws {
        let unmasked = WebSocketFrame(fin: true, opcode: .text, data: ByteBuffer(string: "{}"))
        let masked = WebSocketFrame(fin: true, opcode: .text, maskKey: .random(), data: ByteBuffer(string: "{}"))
        #expect(WebSocketFrameCheck.allows(masked, masked: true) && WebSocketFrameCheck.allows(unmasked, masked: false))
        #expect(!WebSocketFrameCheck.allows(unmasked, masked: true), "a client masks")
        #expect(!WebSocketFrameCheck.allows(masked, masked: false), "a server doesn't")
        var reserved = masked
        reserved.rsv1 = true
        #expect(!WebSocketFrameCheck.allows(reserved, masked: true))
        let opcode = try #require(WebSocketOpcode(encodedWebSocketOpcode: 0x3))
        #expect(
            !WebSocketFrameCheck.allows(
                WebSocketFrame(fin: true, opcode: opcode, maskKey: .random(), data: ByteBuffer()), masked: true))

        for readsMasked in [true, false] {
            let channel = EmbeddedChannel(handler: WebSocketFrameCheck(readsMasked: readsMasked))
            try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
            try channel.writeInbound(readsMasked ? unmasked : masked)
            #expect(try channel.readInbound(as: WebSocketFrame.self) == nil, "not passed on")
            let close = try #require(try channel.readOutbound(as: WebSocketFrame.self))
            // An outbound frame holds its payload unmasked; the encoder masks it on the wire.
            var data = close.data
            let code = data.readInteger(as: UInt16.self)
            #expect(close.opcode == .connectionClose && code == 1002, "\(String(describing: code))")
            #expect((close.maskKey != nil) == !readsMasked)
            #expect(!channel.isActive)
        }
    }

    @Test func aBacklogPausesReadingUntilTheReaderCatchesUp() {
        let backlog = Backlog(limit: 10)
        backlog.added(6)
        #expect(backlog.hasRoom)
        backlog.added(6)
        #expect(!backlog.hasRoom, "12 bytes wait")
        #expect(!backlog.taken(1), "still 11")
        #expect(backlog.taken(6), "under the limit, reading goes on")
        #expect(backlog.hasRoom)
    }
}
