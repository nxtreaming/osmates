import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesXPC

// ADR-0150 points 7 and 8, ADR-0098 points 2 and 3.
@Suite(.timeLimit(.minutes(1))) struct RemoteAuditTests {
    let processes = FakeProcessMonitor()
    let files = FakeHostFileSystem()
    let recorder = FakeAuditRecorder()
    let access: AgentAccess
    let supervisor: VirtualMachineSupervisor
    let queue: JobQueue
    let remote: RemoteSessions

    init() {
        let library = MachineLibrary.fake(store: FakeMachineStore())
        access = AgentAccess(
            store: FakePermissionStore(), identities: FakeCodeIdentity(), processes: processes,
            presenter: FakeApprovalPresenter(), files: files, library: library,
            commandLineIdentifier: FakeCodeIdentity.commandLineIdentifier)
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: library,
            hostNetwork: FakeHostNetwork(), processes: processes, access: access, processIdentifier: 1, version: "1")
        self.supervisor = supervisor
        queue = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: files)
        remote = RemoteSessions(
            store: FakeRemoteStore(settings: RemoteSettings(local: true)), access: access,
            launcher: FakeRemoteHelperLauncher(), sessionEnded: { await supervisor.agentSessionEnded($0) })
    }

    func router() -> Router {
        let (access, supervisor, queue, files, remote) = (access, supervisor, queue, files, remote)
        let router = Router(
            person: DaemonListener.Services(
                service: supervisor, jobs: queue, access: PersonAccess(access, machines: supervisor),
                sessions: supervisor),
            coordinator: supervisor,
            openAgentSession: { _ in throw ServiceError.invalidInput("no process opens a session here") },
            networkObject: { _ in nil }, build: MessageEnvelope.testBuild, host: FakeUpdateHost(),
            restart: Restart(exit: {}), audit: recorder,
            remote: DaemonListener.Remote(
                service: remote, helper: remote, devices: remote, deviceHelper: remote,
                pairedReference: { try await remote.pairedReference($0) },
                connect: { request, client in try await remote.connect(request, client: client) },
                clientAbove: { _ in nil },
                open: { hello in
                    let (session, info, attachment) = try await remote.open(hello)
                    let gate = AgentGate(
                        session: session, supervisor: supervisor, queue: queue, access: access, files: files)
                    return (
                        DaemonListener.Services(
                            service: gate, jobs: gate, access: gate, sessions: gate, session: session),
                        info, { await remote.attachmentEnded(attachment) }
                    )
                },
                helperConnected: { await remote.helperConnected() }, helperEnded: { await remote.helperEnded() }))
        access.whenSessionEnds { await router.agentSessionEnded($0) }
        return router
    }

    func send(
        _ request: DaemonRequest, from peer: Peer, tool: AuditToolCall? = nil, router: Router
    ) async -> DaemonReply {
        await router.respond(to: .success((request, nil)), from: peer, isFirst: peer.receive(), tool: tool).0
    }

    func create(_ name: String, router: Router) async throws -> RemoteTokenCreated {
        let reply = await send(
            .createRemoteToken(RemoteTokenRequest(name: name, profile: .operator, days: 30)),
            from: Peer(role: .app, sessions: supervisor), router: router)
        guard case .remoteTokenCreated(let created) = reply else {
            throw ServiceError.invalidInput("\(reply)")
        }
        return created
    }

    // Everything the trail was given, as text: a secret, or its part after `osm_`, appears nowhere in it.
    func trailHolds(_ secret: String) -> Bool {
        let text = String(describing: recorder.entries)
        return text.contains(secret) || text.contains(secret.dropFirst(4))
    }

    @Test func aTokensCreationAndRevocationNameItNeverItsSecret() async throws {
        let router = router()
        let created = try await create("ci", router: router)
        let revoked = await send(
            .revokeRemoteToken("ci"), from: Peer(role: .commandLine, sessions: supervisor), router: router)
        guard case .done = revoked else {
            Issue.record("\(revoked)")
            return
        }

        let calls = recorder.calls
        #expect(calls.map(\.call.op) == ["createRemoteToken", "revokeRemoteToken"])
        #expect(calls.first?.by == AuditActor(kind: .app))
        #expect(calls.first?.call.detail["name"] == "ci" && calls.first?.call.detail["profile"] == "operator")
        #expect(calls.first?.call.detail["days"] == AuditValue(30) && calls.first?.call.detail.count == 3)
        #expect(calls.last?.call.detail == ["token": "ci"])
        let results = recorder.entries.compactMap { entry in
            if case .result(_, let outcome, let detail) = entry { (outcome.result, detail) } else { nil }
        }
        #expect(results.map(\.0) == [.ok, .ok])
        #expect(results.first?.1 == ["token": AuditValue(created.token.id.rawValue)])
        #expect(!trailHolds(created.secret))
    }

    @Test func aRemoteSessionsRecordCarriesItsTransportListenerAddressAndEra() async throws {
        let router = router()
        let created = try await create("ci", router: router)
        let helper = Peer(role: .remote, sessions: supervisor)
        let hello = RemoteAgentHello(
            credential: .token(RemoteTokenDigest(of: created.secret)), era: .modern, address: "127.0.0.1:52144",
            reportedName: "Claude Code")
        let opened = await send(.openRemoteAgentSession(hello), from: helper, router: router)
        guard case .remoteAgentSession(let info) = opened else {
            Issue.record("\(opened)")
            return
        }
        let session = AgentSessionID.remote(info.id).description
        _ = await send(
            .listVirtualMachines, from: helper, tool: AuditToolCall(name: "vm_list", call: "1"), router: router)

        let records = recorder.entries.compactMap { entry in
            if case .session(let actor, let opened, let detail) = entry { (actor, opened, detail) } else { nil }
        }
        let record = try #require(records.first)
        #expect(records.count == 1 && record.1 && record.0.session == session && record.0.kind == .agent)
        #expect(record.0.clientKind == "remote")
        #expect(record.2["transport"] == "http" && record.2["listener"] == "local")
        #expect(record.2["address"] == "127.0.0.1:52144" && record.2["era"] == "modern")
        #expect(record.2["kind"] == "remote" && record.2["key"] == AuditValue("remote:" + created.token.id.rawValue))
        #expect(record.2["profile"] == "operator" && record.2["reportedName"] == "Claude Code")
        #expect(record.2["process"] == nil)
        let call = try #require(recorder.calls.last)
        #expect(call.call.op == "listVirtualMachines" && call.by.session == session && call.tool?.name == "vm_list")

        // Its token's revocation ends the session, which the trail closes.
        _ = await send(.revokeRemoteToken("ci"), from: Peer(role: .app, sessions: supervisor), router: router)
        let closed = recorder.entries.compactMap { entry in
            if case .session(let actor, false, _) = entry { actor.session } else { nil }
        }
        #expect(closed == [session])
        #expect(!trailHolds(created.secret))
    }

    // ADR-0150 point 6.
    @Test func twoClientsChangesOfDifferentSwitchesBothStay() async throws {
        let router = router()
        let app = Peer(role: .app, sessions: supervisor)
        let person = Peer(role: .commandLine, sessions: supervisor)

        _ = await send(.changeRemoteSettings(RemoteSettingsChange(network: true)), from: app, router: router)
        let reply = await send(.changeRemoteSettings(RemoteSettingsChange(local: false)), from: person, router: router)

        guard case .remoteStatus(let status) = reply else {
            Issue.record("\(reply)")
            return
        }
        #expect(status.settings == RemoteSettings(local: false, network: true))
        #expect(recorder.calls.map(\.call.op) == ["changeRemoteSettings", "changeRemoteSettings"])
        #expect(recorder.calls.map(\.call.detail) == [["network": true], ["local": false]])
    }

    // ADR-0150 point 9: a restarted osmatesd records a holder it recovered with the era and address handed over.
    @Test func aRecoveredSessionsRecordCarriesTheHandedEraAndAddress() async throws {
        let router = router()
        let created = try await create("ci", router: router)
        let id = RemoteSessionID()
        await remote.keep(id, clientKey: created.token.client.key)
        try await remote.handOff([
            RemoteDetachedSession(
                id: id, credential: .token(created.token.id), era: .legacy, address: "127.0.0.1:52200",
                mcpSession: "abc")
        ])
        let hello = RemoteAgentHello(
            credential: .token(RemoteTokenDigest(of: created.secret)), era: .legacy, resuming: id,
            address: "127.0.0.1:52144")
        let opened = await send(
            .openRemoteAgentSession(hello), from: Peer(role: .remote, sessions: supervisor), router: router)
        guard case .remoteAgentSession(let info) = opened, info.id == id else {
            Issue.record("\(opened)")
            return
        }

        let records = recorder.entries.compactMap { entry in
            if case .session(_, true, let detail) = entry { detail } else { nil }
        }
        #expect(records.count == 1)
        #expect(records.first?["era"] == "legacy" && records.first?["address"] == "127.0.0.1:52200")
        let listed = await send(.remoteConnections, from: Peer(role: .app, sessions: supervisor), router: router)
        guard case .remoteConnections(let connections) = listed else {
            Issue.record("\(listed)")
            return
        }
        #expect(connections.map(\.era) == [.legacy] && connections.map(\.address) == ["127.0.0.1:52200"])
    }
}
