import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesXPC

// The router records each request before it is served and its result after, and refuses an agent it cannot record
// (ADR-0098 points 2, 6 and 7).
@Suite(.timeLimit(.minutes(1))) struct DaemonListenerAuditTests {
    let store = FakeMachineStore()
    let processes = FakeProcessMonitor()
    let identities = FakeCodeIdentity()
    let files = FakeHostFileSystem()
    let recorder = FakeAuditRecorder()
    let host = FakeUpdateHost()
    let library: MachineLibrary
    let access: AgentAccess
    let supervisor: VirtualMachineSupervisor
    let queue: JobQueue
    let lookups = Locked(0)

    init() {
        library = .fake(store: store)
        access = AgentAccess(
            store: FakePermissionStore(), identities: identities, processes: processes,
            presenter: FakeApprovalPresenter(), files: files, library: library)
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: library,
            hostNetwork: FakeHostNetwork(), processes: processes, access: access, processIdentifier: 1, version: "1")
        queue = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: files)
    }

    func router(jobs: (any JobService)? = nil) -> Router {
        let (access, supervisor, queue, files, lookups) = (access, supervisor, queue, files, lookups)
        return Router(
            person: DaemonListener.Services(
                service: supervisor, jobs: jobs ?? queue, access: PersonAccess(access, machines: supervisor),
                sessions: supervisor),
            coordinator: supervisor,
            openAgentSession: { hello in
                let session = try await access.openSession(hello)
                let gate = AgentGate(
                    session: session, supervisor: supervisor, queue: queue, access: access, files: files)
                return DaemonListener.Services(
                    service: gate, jobs: gate, access: gate, sessions: gate, session: session)
            },
            networkObject: { _ in nil }, build: MessageEnvelope.testBuild, host: host, restart: Restart(exit: {}),
            audit: recorder, auditing: nil,
            commandLineClient: { pid in
                lookups.withLock { $0 += 1 }
                return AuditActor(kind: .cli, session: "\(pid)@\(pid)", client: "claude-code", clientKind: "team")
            })
    }

    func send(
        _ request: DaemonRequest, from peer: Peer, tool: AuditToolCall? = nil, process: Int32? = nil,
        router: Router? = nil
    ) async -> DaemonReply {
        await (router ?? self.router()).respond(
            to: .success((request, nil)), from: peer, isFirst: peer.receive(), tool: tool, process: process
        ).0
    }

    func peer(_ role: PeerRole) -> Peer {
        Peer(role: role, sessions: supervisor)
    }

    func agentPeer() async throws -> Peer {
        processes.run(300, startedAt: Date(timeIntervalSince1970: 300), parent: 1)
        processes.run(500, startedAt: Date(timeIntervalSince1970: 500), parent: 300)
        identities.sign(try #require(processes.owner(300)), as: PeerRoleTests.claude)
        let peer = peer(.commandLine)
        _ = await send(.openAgentSession(AgentSessionHello(processIdentifier: 500, profile: .full)), from: peer)
        return peer
    }

    func machine() async throws {
        _ = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
    }

    var calls: [String] {
        recorder.calls.map(\.call.op)
    }

    @Test func recordsTheCallBeforeTheServiceAndTheResultAfter() async throws {
        try await machine()
        let reply = await send(.deleteMachine(named: "dev"), from: peer(.app))
        guard case .done = reply else {
            Issue.record("\(reply)")
            return
        }
        let entries = recorder.entries
        guard case .call(let call, let by, nil, let ticket)? = entries.first,
            case .result(ticket?, let outcome, _)? = entries.last
        else {
            Issue.record("\(entries)")
            return
        }
        #expect(call.op == "deleteMachine" && call.machine == AuditMachine(name: "dev") && by.kind == .app)
        #expect(outcome == .ok && entries.count == 2)
    }

    // The login job's request is osmatesd's own, in the session `login`, and names no machine (ADR-0123 point 6).
    @Test func recordsTheLoginAsOsmatesds() async throws {
        var router = router()
        router.startAtLogin = {}
        let reply = await send(.startAtLogin, from: peer(.login), router: router)
        guard case .done = reply else {
            Issue.record("\(reply)")
            return
        }
        let entries = recorder.entries
        guard case .call(let call, let by, nil, let ticket)? = entries.first,
            case .result(ticket?, let outcome, _)? = entries.last
        else {
            Issue.record("\(entries)")
            return
        }
        #expect(call.op == "startAtLogin" && call.machine == nil && call.detail.isEmpty)
        #expect(by == AuditActor(kind: .osmatesd, session: "login"))
        #expect(outcome == .ok && entries.count == 2)
        #expect(lookups.withLock { $0 } == 0, "no command line is looked up")
    }

    @Test func refusesAnAgentItCannotRecordWithoutReachingTheService() async throws {
        try await machine()
        let peer = try await agentPeer()
        recorder.refuseAgents("No space left on device")
        let reply = await send(
            .deleteMachine(named: "dev"), from: peer, tool: AuditToolCall(name: "vm_delete", call: "3"))
        guard case .failure(.auditUnavailable("No space left on device")) = reply else {
            Issue.record("\(reply)")
            return
        }
        #expect(try await library.machine(named: "dev").name == "dev", "osmatesd did not act")
        #expect(recorder.results.isEmpty)
    }

    @Test func letsThePersonGoOnWhenTheTrailCannotWrite() async throws {
        try await machine()
        recorder.refuseAgents("No space left on device")
        let reply = await send(.deleteMachine(named: "dev"), from: peer(.commandLine), process: 600)
        guard case .done = reply else {
            Issue.record("\(reply)")
            return
        }
        #expect(calls == ["deleteMachine"])
    }

    @Test func recordsAnAgentsSessionOpenAndEnd() async throws {
        let peer = try await agentPeer()
        await router().ended(peer)
        let sessions = recorder.entries.compactMap { entry -> (AuditActor, Bool, [String: AuditValue])? in
            if case .session(let actor, let opened, let detail) = entry { (actor, opened, detail) } else { nil }
        }
        #expect(sessions.map(\.1) == [true, false])
        #expect(
            sessions.allSatisfy { $0.0.kind == .agent && $0.0.session == "500@500" && $0.0.client == "claude-code" })
        #expect(sessions.first?.2["profile"] == "full" && sessions.first?.2["process"] == 500)
        #expect(sessions.first?.2["organization"] == "Anthropic PBC")
    }

    @Test func recordsEachToolCallOnce() async throws {
        try await machine()
        let peer = try await agentPeer()
        let list = try #require(AuditToolCall(name: "vm_list", call: "5"))
        _ = await send(.listVirtualMachines, from: peer, tool: list)
        _ = await send(.library(includingSpace: false), from: peer, tool: list)
        let wait = try #require(AuditToolCall(name: "job_status", call: "6"))
        _ = await send(.job(JobID(), wait: .zero), from: peer, tool: wait)
        _ = await send(.job(JobID(), wait: .zero), from: peer, tool: wait)
        #expect(calls == ["listVirtualMachines", "job"])
        #expect(recorder.calls.map(\.tool) == [list, wait])
        #expect(recorder.results.count == 2)
        #expect(recorder.results.last?.result == .failed)
    }

    @Test func takesTheToolCallOnlyFromAnAgentsSession() async throws {
        try await machine()
        let tool = try #require(AuditToolCall(name: "vm_delete", call: "9"))
        _ = await send(.deleteMachine(named: "dev"), from: peer(.commandLine), tool: tool, process: 600)
        #expect(recorder.calls.map(\.tool) == [nil])
        _ = await send(.listVirtualMachines, from: peer(.app), tool: tool)
        #expect(recorder.calls.count == 1)
    }

    @Test func namesTheCommandLinesClient() async throws {
        try await machine()
        let reader = peer(.commandLine)
        _ = await send(.info(machine: "dev", includingSpace: false), from: reader, process: 601)
        _ = await send(.listVirtualMachines, from: reader, process: 601)
        #expect(lookups.value == 0 && recorder.entries.isEmpty, "the person's reads ask nothing")

        let person = peer(.commandLine)
        let router = router()
        _ = await send(
            .createSnapshot(machine: "dev", name: "a", includingMemory: false), from: person, process: 600,
            router: router)
        _ = await send(.deleteMachine(named: "dev"), from: person, process: 600, router: router)
        let sessions = recorder.entries.filter { if case .session = $0 { true } else { false } }
        #expect(sessions.count == 1)
        #expect(lookups.value == 1)
        #expect(
            recorder.calls.allSatisfy {
                $0.by == AuditActor(kind: .cli, session: "600@600", client: "claude-code", clientKind: "team")
            })
        #expect(calls == ["createSnapshot", "deleteMachine"])
    }

    @Test func recordsARequestTheCallerMayNotSend() async throws {
        _ = await send(.checkIn(VirtualMachineID(), worker: 7), from: peer(.commandLine), process: 600)
        #expect(calls == ["checkIn"])
        #expect(recorder.results.first?.result == .failed && recorder.results.first?.error == "invalidInput")

        let agent = try await agentPeer()
        _ = await send(.setPassword("pw-7f3a", machine: "dev"), from: agent)
        #expect(calls == ["checkIn", "setPassword"])
        #expect(recorder.results.last?.result == .refused && recorder.results.last?.reason == "person only")
        #expect(!"\(recorder.entries)".contains("pw-7f3a"))
    }

    @Test func recordsTheAppsDrain() async throws {
        let drain = BootstrapMessages.drain(
            ["job-0123456789ab": .cancel], application: "/Applications/OSMates.app", build: "bbbb2222")
        _ = await router().reply(to: BootstrapRequest(name: "drain", message: drain), from: peer(.app))
        #expect(calls == ["updateDrain"])
        #expect(recorder.calls.first?.call.detail["choices"] == .object(["job-0123456789ab": "cancel"]))
        #expect(recorder.calls.first?.by.kind == .app && recorder.results == [.ok])
    }

    @Test func refusesAuditRequestsFromAnAgentsSession() async throws {
        let peer = try await agentPeer()
        for request in [DaemonRequest.auditRecords(AuditQuery()), .auditMachines, .verifyAudit] {
            guard case .failure(.notPermitted(let denial)) = await send(request, from: peer) else {
                Issue.record("\(request) reached an agent's session.")
                continue
            }
            #expect(denial.reason == .personOnly)
        }
    }

    // ADR-0100 point 17: osmatesd's own log for the app and the person, at most 1 MiB, never for an agent's session.
    @Test func servesItsOwnLogToThePersonOnly() async throws {
        var router = router()
        router.daemonLog = { since, limit in "since \(Int(since.timeIntervalSince1970)) up to \(limit)" }
        let request = DaemonRequest.daemonLog(since: Date(timeIntervalSince1970: 60), limit: 1 << 20)
        guard case .log(let text) = await send(request, from: peer(.commandLine), router: router) else {
            Issue.record("the person's daemonLog")
            return
        }
        #expect(text == "since 60 up to 1048576")
        let tooMuch = DaemonRequest.daemonLog(since: .now, limit: (1 << 20) + 1)
        guard case .failure(.invalidInput) = await send(tooMuch, from: peer(.app), router: router) else {
            Issue.record("a limit over 1 MiB was served")
            return
        }
        let agent = try await agentPeer()
        guard case .failure(.notPermitted(let denial)) = await send(request, from: agent, router: router) else {
            Issue.record("an agent's session read osmatesd's log")
            return
        }
        #expect(denial.reason == .personOnly)
    }

    @Test func bindsTheTicketForTheServices() async throws {
        let jobs = TicketReadingJobs()
        _ = await send(.startJob(.deleteMachine("dev"), source: nil), from: peer(.app), router: router(jobs: jobs))
        guard case .call(_, _, _, let ticket)? = recorder.entries.first else {
            Issue.record("\(recorder.entries)")
            return
        }
        #expect(jobs.tickets == [ticket])
    }
}

// A job service that only notes the ticket it is called with.
private final class TicketReadingJobs: JobService {
    private let seen = Mutex<[AuditTicket?]>([])

    var tickets: [AuditTicket?] {
        seen.withLock { $0 }
    }

    func startJob(_ request: JobRequest, media: HandedSource?) async throws -> JobStatus {
        seen.withLock { $0.append(AuditContext.ticket) }
        return JobStatus(id: JobID(), kind: request.kind, summary: "", machine: request.machine)
    }

    func job(_ id: JobID, waiting wait: Duration) async throws -> JobStatus {
        throw ServiceError.noSuchJob(id.description)
    }

    func jobOutput(_ id: JobID, stream: GuestOutputStream, at offset: UInt64, length: Int, waiting wait: Duration)
        async throws -> GuestOutputChunk
    {
        throw ServiceError.noSuchJob(id.description)
    }

    func cancelJob(_ id: JobID) async throws {}

    func jobs() async throws -> [JobStatus] { [] }
}
