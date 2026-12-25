import Foundation
import HTTPTypes
import Network
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesMobileDomain
import OSMatesMobileKeys
import OSMatesPlatform
import OSMatesRemoteProtocol
import OSMatesScreenViewer
import OSMatesScreenWire
import Synchronization
import Testing

@testable import OSMatesMacClient

// What the app and osmates-remoted say to each other about a connection to another Mac.
@Suite(.timeLimit(.minutes(1))) struct MacRelayTests {
    // One end of a screen that answers with what it was sent.
    final class Echo: ScreenChannel {
        private let stream: AsyncStream<Data>
        private let echo: AsyncStream<Data>.Continuation
        let closed = Mutex<ScreenClose?>(nil)

        init() { (stream, echo) = AsyncStream.makeStream(of: Data.self) }

        func receive() async throws(ChannelEnd) -> Data {
            for await message in stream { return message }
            throw ChannelEnd(closed.withLock { $0 })
        }
        func send(_ message: Data) { echo.yield(message) }
        func ping() async -> Bool { true }
        func close(_ code: ScreenClose) {
            closed.withLock { $0 = $0 ?? code }
            echo.finish()
        }
    }

    @Test func aScreensMessagesPingsAndEndGoThrough() async throws {
        let (local, handed) = try #require(MacDialing.pair())
        let relay = MacRelay(identity: try await MemoryKeys().tls(), agent: ClientMac.agent)
        let far = Echo()
        let carrying = Task { await relay.carry(far, over: SocketPairs.screen(local)) }
        let near = RelayedScreen(SocketPairs.screen(handed))
        for size in [1, 5, 70_000] {
            let message = Data(repeating: 0x20, count: size)
            near.send(message)
            #expect(try await near.receive() == message)
        }
        // The answer to a ping comes to the one that reads.
        async let after = near.receive()
        #expect(await near.ping())
        far.send(Data([1]))
        #expect(try await after == Data([1]))
        far.close(.machineStopped)
        let end = await #expect(throws: ChannelEnd.self) { try await near.receive() }
        #expect(end?.code == .machineStopped)
        #expect(await near.ping() == false)
        await carrying.value
    }

    @Test func theAppsEndClosesTheOthersScreen() async throws {
        let (local, handed) = try #require(MacDialing.pair())
        let relay = MacRelay(identity: try await MemoryKeys().tls(), agent: ClientMac.agent)
        let far = Echo()
        let carrying = Task { await relay.carry(far, over: SocketPairs.screen(local)) }
        RelayedScreen(SocketPairs.screen(handed)).close(.done)
        await carrying.value
        #expect(far.closed.withLock { $0 } == .done)
    }

    // Agents have a way of their own, which names their program, and the connection's fields are osmates-remoted's.
    @Test(arguments: ["/mcp", "/v1", "/v1/../mcp", "/v1/..", "/v1/%2e%2E/mcp", "https://other/v1/mac", ""])
    func onlyTheDocumentsPathsGo(_ path: String) {
        #expect(
            RelayRequest(HTTPRequest(method: .get, scheme: nil, authority: nil, path: path), body: nil).request == nil)
    }

    @Test func aRequestCannotNameAnAgentOrAHost() {
        for name in ["OSMates-Agent", "Host", "Cookie", "Transfer-Encoding"].compactMap({ HTTPTypes.HTTPField.Name($0) }
        ) {
            let request = HTTPRequest(
                method: .get, scheme: nil, authority: nil, path: "/v1/mac", headerFields: [name: "x"])
            #expect(RelayRequest(request, body: nil).request == nil)
        }
        let plain = HTTPRequest(
            method: .post, scheme: nil, authority: nil, path: "/v1/mac", headerFields: [.accept: "application/json"])
        #expect(RelayRequest(plain, body: Data("{}".utf8)).request == plain)
        // The generated client says how long a body is.
        var counted = plain
        counted.headerFields[.contentLength] = "2"
        #expect(RelayRequest(counted, body: Data("{}".utf8)).request == plain)
    }

    @Test func aScreensFrameIsReadBackOrRefused() {
        for message in [ScreenRelayMessage.message(Data([1, 2, 3])), .ping(7), .pong(.max), .end(nil), .end(4001)] {
            #expect(ScreenRelayMessage(message.encoded) == message)
        }
        for bytes in [Data(), Data([0x51]), Data([0x52, 0, 0, 0, 1, 9]), Data([0x60, 0, 0, 0, 0])] {
            #expect(ScreenRelayMessage(bytes) == nil)
        }
    }

    @Test func aStatusThatIsNoneIsNoAnswer() {
        #expect(HTTPResponse(status: 204, fields: [])?.status == .noContent)
        for status in [-1, 0, 1000, .max] { #expect(HTTPResponse(status: status, fields: []) == nil) }
    }

    // macOS denies the local network while its question is open too, and lets the connection on once it is answered.
    @Test func aDeniedNetworkIsSaidUnlessThePersonAllowsItInTime() async throws {
        let studio = NWEndpoint.hostPort(host: .ipv4(IPv4Address("192.168.1.20")!), port: 7331)
        func address(_ states: [NWConnection.State]) async throws(MacFailure) -> MacAddress {
            let (stream, state) = AsyncStream.makeStream(of: NWConnection.State.self)
            for each in states { state.yield(each) }
            state.finish()
            return try await BonjourAddress.address(in: stream, reason: { nil }, endpoint: { studio })
        }
        let denied = NWConnection.State.waiting(.dns(-65570))
        await #expect(throws: MacFailure.localNetworkDenied) { try await address([.preparing, denied]) }
        await #expect(throws: MacFailure.unreachable) { try await address([.preparing]) }
        #expect(
            try await address([denied, .preparing, .ready])
                == MacAddress(host: "192.168.1.20", port: 7331, kind: .localNetwork))
    }

    // A question is shown here only when every part of it can be.
    @Test func aQuestionIsShownWholeOrNotAtAll() throws {
        let machine = VirtualMachineID()
        let asked = ApprovalID()
        func question(
            _ subject: AgentQuestion.Subject, for durations: [AllowDuration] = [.once],
            identity: Asker.Identity = .signed(by: "Example Inc.")
        ) -> AgentQuestion {
            AgentQuestion(
                id: "\(asked)", macID: "studio", title: "", summary: "",
                asker: Asker(name: "agent", identity: identity), machineID: machine.description, machineName: "dev",
                subject: subject, durations: durations, askedAt: .now, expiresAt: .now + 60)
        }
        let request = try #require(ApprovalRequest(question(.deleteMachine(snapshotCount: 2))))
        #expect(request.id == asked && request.durations == [.once])
        let forward = AgentQuestion.Forward(transport: "udp", macPort: 8080, guestPort: 80)
        let subjects: [(AgentQuestion.Subject, [AllowDuration], ApprovalSubject)] = [
            (.newMachines, [.always, .session], .newMachines),
            (
                .machine([.init(path: "/Users/me/work", isReadOnly: true)]), [.always, .session],
                .machine(
                    machine, name: "dev",
                    shares: [SharedFolder(name: "work", folder: URL(filePath: "/Users/me/work"), readOnly: true)])
            ),
            (.folder(.init(path: "/a", isInto: true)), [.always, .once], .folder(path: "/a", access: .into)),
            (
                .folder(.init(path: "/a", isInto: false)), [.once],
                .folder(path: "/a", access: .from, onlyOnce: true)
            ),
            (.file(.init(path: "/a/b", isInto: false)), [.once], .file(path: "/a/b", access: .from)),
            (
                .forward([forward]), [.once],
                .forward(
                    machine, name: "dev",
                    forwards: [PortForward(transport: .udp, hostPort: 8080, guest: .localhost, guestPort: 80)])
            ),
            (
                .destination(rule: "tcp [2001:db8::/32]:443", reason: "why"), [.once],
                .destination(machine, name: "dev", rule: try EgressRule("tcp [2001:db8::/32]:443"), reason: "why")
            ),
            (
                .usb(.init(name: "Key", vendorID: 1, productID: 2)), [.once],
                .usb(machine, name: "dev", device: USBDeviceKey(vendorID: 1, productID: 2, name: "Key"))
            ),
        ]
        for (theirs, durations, ours) in subjects {
            #expect(ApprovalRequest(question(theirs, for: durations))?.subject == ours, "\(ours)")
        }
        #expect(ApprovalRequest(question(.other)) == nil)
        #expect(ApprovalRequest(question(.newMachines)) == nil, "another choice than this Mac would offer")
        #expect(ApprovalRequest(question(.deleteMachine(snapshotCount: 2), identity: .unknown)) == nil)
        #expect(ApprovalRequest(question(.destination(rule: "all of it", reason: ""))) == nil)
    }
}
