import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesMCP
import OSMatesRemote
import OSMatesTesting
import Synchronization
import Testing

// ADR-0150 points 3 and 9.
@Suite(.timeLimit(.minutes(1))) struct RemoteHelperTests {
    let daemon = FakeRemoteSessionOpener()
    let service = FakeRemoteHelperService()
    let listener = FakeRemoteListener()
    let timing = RemoteHelper.Timing(
        silence: .milliseconds(300), wait: .milliseconds(50), sweep: .seconds(60), bind: .milliseconds(200),
        bindRetry: .milliseconds(20))

    func helper(_ endpoint: any RemoteEndpoint, listening: @escaping @Sendable () throws -> any RemoteListener)
        -> RemoteHelper
    {
        RemoteHelper(daemon: service, endpoint: endpoint, listen: { try listening() }, timing: timing)
    }

    func endpoint() -> MCPEndpoint {
        MCPEndpoint(rules: .local, opener: daemon) { link, send in
            MCPServer(
                toolbox: VirtualMachineToolbox(
                    service: link.service, jobs: link.jobs, recognizer: FakeTextRecognizer(),
                    profile: link.session.profile, openFile: { _ in throw ServiceError.invalidInput("no files") },
                    openSource: { _ in throw ServiceError.invalidInput("no files") }),
                name: "osmates", version: "1.0", instructions: VirtualMachineToolbox.instructions, routing: send)
        }
    }

    func modernRequest(_ endpoint: MCPEndpoint) async throws {
        let head = HTTPHead(
            method: "POST", target: "/mcp",
            fields: [
                HTTPField("Host", "127.0.0.1:7330"), HTTPField("Content-Type", "application/json"),
                HTTPField("Authorization", "Bearer \(daemon.secret.text)"),
                HTTPField("MCP-Protocol-Version", "2026-07-28"), HTTPField("Mcp-Method", "tools/list"),
            ])
        let body: JSONValue = [
            "jsonrpc": "2.0", "id": 1, "method": "tools/list",
            "params": ["_meta": ["io.modelcontextprotocol/protocolVersion": "2026-07-28"]],
        ]
        guard
            case .stream(let reply) = await endpoint.respond(
                to: head, body: try JSONEncoder().encode(body), peer: "127.0.0.1:50000")
        else { throw HelperFailure(description: "no stream") }
        for await _ in reply.parts {}
    }

    @Test func exitsWhenNothingIsOn() async {
        let off = FakeRemoteHelperService(settings: RemoteSettings(local: false))
        let helper = RemoteHelper(daemon: off, endpoint: endpoint(), listen: { self.listener }, timing: timing)
        #expect(await helper.run() == .nothingOn)
        #expect(RemoteHelper.Exit.nothingOn.status == 0 && RemoteHelper.Exit.cannotListen("x").status == 1)
    }

    @Test func listensWhileLocalIsOnAndExitsWhenItGoesOff() async throws {
        let listens = Locked(0)
        let helper = helper(endpoint()) {
            listens.withLock { $0 += 1 }
            return self.listener
        }
        async let running = helper.run()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { listens.value == 1 }
        service.change { $0.settings.local = false }
        #expect(await running == .nothingOn)
        #expect(listener.closed == 1 && listens.value == 1)
    }

    @Test func aPortStillHeldIsTriedAgainThenItGivesUp() async {
        let helper = helper(endpoint()) { throw POSIXError(.EADDRINUSE) }
        guard case .cannotListen = await helper.run() else {
            Issue.record("it listened")
            return
        }
    }

    @Test func exitsWhenOsmatesdIsSilentAndHandsItsSessionsOver() async throws {
        let endpoint = endpoint()
        let helper = helper(endpoint) { self.listener }
        async let running = helper.run()
        try await modernRequest(endpoint)
        service.fail(with: XPCLikeFailure())
        #expect(await running == .osmatesdSilent)
        #expect(service.handed.count == 1 && service.handed.first?.map(\.id) == daemon.opened.map(\.session.id))
    }

    @Test func exitsWhenOsmatesdNeverAnswersItsWait() async throws {
        let endpoint = endpoint()
        let helper = helper(endpoint) { self.listener }
        async let running = helper.run()
        try await modernRequest(endpoint)
        service.goSilent()
        let started = ContinuousClock.now
        #expect(await running == .osmatesdSilent)
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(listener.closed == 1 && service.handed.first?.count == 1)
    }

    // ADR-0150 point 9: exit 0 so launchd starts the new build's helper.
    @Test func drainOnUpdate() async throws {
        let endpoint = endpoint()
        let helper = helper(endpoint) { self.listener }
        async let running = helper.run()
        try await modernRequest(endpoint)
        service.fail(with: ServiceError.otherBuild(ServiceIdentity.sample))
        #expect(await running == .otherBuild)
        #expect(RemoteHelper.Exit.otherBuild.status == 0)
        #expect(listener.closed == 1)
        let handed = try #require(service.handed.first)
        #expect(handed.map(\.id) == daemon.opened.map(\.session.id) && handed.first?.era == .modern)
        #expect(daemon.closed == daemon.opened.map(\.session.id) && daemon.ended.isEmpty, "osmatesd keeps them")
    }

    // launchd's SIGTERM at a logout, an unregister or an update, also while the listener opens.
    @Test func drainAtSIGTERM() async throws {
        let endpoint = endpoint()
        let listens = Locked(0)
        let helper = helper(endpoint) {
            listens.withLock { $0 += 1 }
            return self.listener
        }
        async let running = helper.run()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { listens.value == 1 }
        try await modernRequest(endpoint)
        await helper.drain()
        #expect(await running == .drained)
        #expect(service.handed.first?.count == 1 && listener.closed == 1)
        #expect(await endpoint.sessionCount == 0)
    }

    // The process exits when `run` returns: it returns only once the hand-over that SIGTERM began is done.
    @Test func runReturnsOnlyAfterTheHandOver() async throws {
        let kept = RemoteDetachedSession(
            id: RemoteSessionID(), credential: .token(RemoteTokenID()), era: .modern, address: "")
        let endpoint = FakeRemoteEndpoint(sessions: [kept])
        let listens = Locked(0)
        // A held hand-off past its silence is cut short, which load could make happen before the release.
        var patient = timing
        patient.silence = .seconds(10)
        let helper = RemoteHelper(
            daemon: service, endpoint: endpoint,
            listen: {
                listens.withLock { $0 += 1 }
                return self.listener
            }, timing: patient)
        let returned = Locked<RemoteHelper.Exit?>(nil)
        async let running: RemoteHelper.Exit = {
            let exit = await helper.run()
            returned.withLock { $0 = exit }
            return exit
        }()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { listens.value == 1 }
        service.holdHandOffs()
        async let draining: Void = helper.drain()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { service.handOffsWaiting == 1 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(returned.value == nil, "run waits for the hand-over")
        service.releaseHandOffs()
        await draining
        #expect(await running == .drained)
        #expect(service.handed == [[kept]] && listener.closed == 1)
    }

    // A funnel OSMates added keeps the helper running with everything off, until it is removed (ADR-0194).
    @Test func aFunnelLeftKeepsTheHelperUntilItIsRemoved() async throws {
        let record = FunnelRecord(name: try #require(TailnetName("studio.tail1234.ts.net")))
        let off = FakeRemoteHelperService(settings: RemoteSettings())
        off.change { $0.cloud = CloudHelperState(funnel: record) }
        let funnel = FakeFunnel(port: FunnelPort(forward: record.forward, funnel: true))
        let clients = FakeCloudClients()
        let cloud = CloudService(
            funnel: funnel, service: clients, macName: "Studio", makeMCP: { _ in self.endpoint() },
            listen: { _, _ in FakeRemoteListener() })
        let helper = RemoteHelper(
            daemon: off, endpoint: endpoint(), listen: { self.listener }, cloud: cloud, timing: timing)
        async let running = helper.run()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            funnel.steps == [.remove(record)] && clients.calls.records == [nil]
        }
        off.change { $0.cloud = CloudHelperState() }
        #expect(await running == .nothingOn)
    }
}

struct HelperFailure: Error, CustomStringConvertible {
    let description: String
}

struct XPCLikeFailure: Error {}

extension ServiceIdentity {
    static let sample = ServiceIdentity(
        build: AppBuild(version: "0.2.0", signature: "bbbb2222", engine: nil), application: "/Applications/OSMates.app",
        processIdentifier: 512, phase: .serving)
}
