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
            presenter: FakeApprovalPresenter(), files: files, library: library,
            commandLineIdentifier: FakeCodeIdentity.commandLineIdentifier)
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: library,
            hostNetwork: FakeHostNetwork(), processes: processes, access: access, processIdentifier: 1, version: "1")
        queue = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: files)
    }

    // `sessions` takes the agents' input ends; `opened` runs once a hello found its session, new or not, before the
    // hello gets its caller.
    func router(
        jobs: (any JobService)? = nil, sessions: (any ClientSessions)? = nil,
        opened: @escaping @Sendable (AgentSession, Bool) async -> Void = { _, _ in }
    ) -> Router {
        let (access, supervisor, queue, files, lookups) = (access, supervisor, queue, files, lookups)
        return Router(
            person: DaemonListener.Services(
                service: supervisor, jobs: jobs ?? queue, access: PersonAccess(access, machines: supervisor),
                sessions: supervisor),
            coordinator: supervisor,
            openAgentSession: { hello in
                let (session, isNew) = try await access.openSession(hello)
                await opened(session, isNew)
                let gate = AgentGate(
                    session: session, supervisor: supervisor, queue: queue, access: access, files: files)
                return DaemonListener.Services(
                    service: gate, jobs: gate, access: gate, sessions: sessions ?? gate, session: session)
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
        origin: AuditOrigin? = nil, router: Router? = nil
    ) async -> DaemonReply {
        await (router ?? self.router()).respond(
            to: .success((request, nil)), from: peer, isFirst: peer.receive(), tool: tool, process: process,
            origin: origin
        ).0
    }

    func peer(_ role: PeerRole) -> Peer {
        Peer(role: role, sessions: supervisor)
    }

    // `osmates mcp` (500) under Claude Code (300).
    func agentPeer(router: Router? = nil) async throws -> Peer {
        processes.run(300, startedAt: Date(timeIntervalSince1970: 300), parent: 1)
        processes.run(500, startedAt: Date(timeIntervalSince1970: 500), parent: 300)
        identities.sign(try #require(processes.owner(300)), as: PeerRoleTests.claude)
        identities.sign(try #require(processes.owner(500)), as: FakeCodeIdentity.commandLine)
        let peer = peer(.commandLine)
        _ = await send(
            .openAgentSession(AgentSessionHello(processIdentifier: 500, kind: .mcp(profile: .full, reportedName: nil))),
            from: peer, router: router)
        return peer
    }

    // `osmates agent` as process `process`, a child of Claude Code (300) through zsh (400).
    func runCommand(_ process: Int32) throws {
        processes.run(300, startedAt: Date(timeIntervalSince1970: 300), parent: 1)
        processes.run(400, startedAt: Date(timeIntervalSince1970: 400), parent: 300)
        processes.run(process, startedAt: Date(timeIntervalSince1970: Double(process)), parent: 400)
        identities.sign(try #require(processes.owner(300)), as: PeerRoleTests.claude)
        identities.sign(try #require(processes.owner(400)), as: FakeCodeIdentity.platform("/bin/zsh"))
        identities.sign(try #require(processes.owner(process)), as: FakeCodeIdentity.commandLine)
    }

    func commandHello(_ process: Int32) -> DaemonRequest {
        .openAgentSession(AgentSessionHello(processIdentifier: process, kind: .command))
    }

    // The command's hello, on a connection of its own.
    func commandPeer(_ process: Int32, router: Router) async throws -> Peer {
        try runCommand(process)
        let peer = peer(.commandLine)
        let reply = await send(commandHello(process), from: peer, router: router)
        if case .done = reply {} else { Issue.record("\(reply)") }
        return peer
    }

    var sessionRecords: [(actor: AuditActor, opened: Bool, detail: [String: AuditValue])] {
        recorder.entries.compactMap { entry in
            if case .session(let actor, let opened, let detail) = entry { (actor, opened, detail) } else { nil }
        }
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

    // ADR-0077 point 10.
    @Test func anUndoCarriesTheConfirmedSnapshotAndItsRefusalCrosses() async throws {
        try await machine()
        let dev = try await library.machine(named: "dev")
        func taken(by client: String) async throws -> SnapshotRecord {
            let mark = AgentSessionMark(
                clientKey: client, clientName: client,
                session: .process(MachineOwner(processIdentifier: 4242, startedAt: .now)), startedAt: .now)
            return try await supervisor.takeSnapshot(of: dev, origin: .agentSession(mark), includingMemory: false)
        }
        let confirmed = try await taken(by: "codex")
        let latest = try await taken(by: "claude-code")

        let refused = await send(.undoAgentSession(machine: "dev", expecting: confirmed.id), from: peer(.app))
        let undone = await send(.undoAgentSession(machine: "dev", expecting: latest.id), from: peer(.commandLine))

        guard case .failure(let error) = refused, case .reverted(let result) = undone else {
            Issue.record("\(refused) \(undone)")
            return
        }
        #expect(error == .sessionSnapshotChanged(machine: "dev", latest: latest.name))
        #expect(result.status.name == "dev" && result.savedBefore?.name == "Before undoing claude-code session")
        #expect(await store.reverts.map(\.snapshot) == [latest.id])
        let calls = recorder.calls.filter { $0.call.op == "undoAgentSession" }
        #expect(
            calls.map(\.call.detail) == [
                ["snapshot": AuditValue(confirmed.id.uuidString)], ["snapshot": AuditValue(latest.id.uuidString)],
            ])
        let outcomes = recorder.entries.compactMap { entry in
            if case .result(_, let outcome, _) = entry { outcome.error } else { nil }
        }
        #expect(outcomes.contains("sessionSnapshotChanged"))
    }

    // The app's App Intents are the app's, in the session `shortcuts`; the same mark from anyone else counts for
    // nothing (ADR-0180).
    @Test func recordsTheShortcutsOriginOnlyFromTheApp() async throws {
        try await machine()
        _ = await send(.deleteMachine(named: "nothing"), from: peer(.app), origin: .shortcuts)
        _ = await send(.deleteMachine(named: "nothing"), from: peer(.commandLine), origin: .shortcuts)
        let actors = recorder.entries.compactMap { entry in
            if case .call(_, let by, _, _) = entry { by } else { nil }
        }
        #expect(actors.first == AuditActor(kind: .app, session: "shortcuts"))
        #expect(actors.count == 2 && actors.last?.kind == .cli && actors.last?.session != "shortcuts")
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

    // The trail closes a session when its process exits, not when a connection ends (ADR-0143).
    @Test func recordsAnAgentsSessionOpenAndEnd() async throws {
        let router = router()
        access.whenSessionEnds { await router.agentSessionEnded($0) }
        let peer = try await agentPeer(router: router)
        await peer.connectionEnded()
        #expect(sessionRecords.map(\.opened) == [true])

        processes.exit(500)
        try await eventually { sessionRecords.count == 2 }

        #expect(sessionRecords.map(\.opened) == [true, false])
        #expect(
            sessionRecords.allSatisfy {
                $0.actor.kind == .agent && $0.actor.session == "500@500" && $0.actor.client == "claude-code"
            })
        let opened = try #require(sessionRecords.first?.detail)
        #expect(opened["profile"] == "full" && opened["process"] == 500 && opened["transport"] == "mcp")
        #expect(opened["organization"] == "Anthropic PBC")
    }

    // Two commands of one client are one session: opened once, its caller shared (ADR-0143).
    @Test func aSessionOpensOnceAcrossConnections() async throws {
        let router = router()
        let first = try await commandPeer(600, router: router)
        let second = try await commandPeer(601, router: router)

        #expect(sessionRecords.map(\.opened) == [true])
        #expect(sessionRecords.first?.actor.session == "300@300")
        #expect(sessionRecords.first?.detail["transport"] == "command")
        #expect(first.input === second.input)
        #expect(first.input.caller == .agent(.process(try #require(processes.owner(300)))))
    }

    // Two commands a client starts at once: the hello that finds the session open may get its caller before the one
    // that opened it, and is served too. The hello that opened it waits here, up to 2 s, for the session's open record.
    @Test func twoFirstCommandsAtOnceShareOneSession() async throws {
        let recorder = recorder
        let recorded: @Sendable () -> Bool = {
            recorder.entries.contains { if case .session = $0 { true } else { false } }
        }
        let router = router(opened: { _, isNew in
            for _ in 0..<400 where isNew && !recorded() {
                try? await Task.sleep(for: .milliseconds(5))
            }
        })
        try runCommand(600)
        try runCommand(601)
        let (first, second) = (peer(.commandLine), peer(.commandLine))

        async let firstReply = send(commandHello(600), from: first, router: router)
        async let secondReply = send(commandHello(601), from: second, router: router)
        let replies = await [firstReply, secondReply]

        #expect(replies.allSatisfy { if case .done = $0 { true } else { false } }, "\(replies)")
        #expect(sessionRecords.map(\.opened) == [true])
        #expect(first.input === second.input)
        #expect(first.input.caller == .agent(.process(try #require(processes.owner(300)))))
    }

    // The client exits while its first hello is answered: the trail opens the session before it closes it, or the
    // hello is refused and the trail has neither; no caller is left for it.
    @Test func aClientGoneDuringItsHelloIsOpenedThenClosed() async throws {
        let processes = processes
        let ended = Locked<AgentSession?>(nil)
        let router = router(opened: { session, _ in processes.exit(session.id.process?.processIdentifier ?? 0) })
        access.whenSessionEnds { session in
            await router.agentSessionEnded(session)
            ended.withLock { $0 = session }
        }
        processes.run(300, startedAt: Date(timeIntervalSince1970: 300), parent: 1)
        processes.run(500, startedAt: Date(timeIntervalSince1970: 500), parent: 300)
        identities.sign(try #require(processes.owner(300)), as: PeerRoleTests.claude)
        identities.sign(try #require(processes.owner(500)), as: FakeCodeIdentity.commandLine)

        let reply = await send(
            .openAgentSession(AgentSessionHello(processIdentifier: 500, kind: .mcp(profile: .full, reportedName: nil))),
            from: peer(.commandLine), router: router)
        try await eventually { ended.value != nil }

        if case .done = reply {
            try await eventually { sessionRecords.count == 2 }
            #expect(sessionRecords.map(\.opened) == [true, false])
        } else {
            guard case .failure(.notPermitted(let denial)) = reply, denial.reason == .sessionEnded else {
                Issue.record("\(reply)")
                return
            }
            #expect(sessionRecords.isEmpty)
        }
        #expect(router.agentInputs.isEmpty)
    }

    // A key a command held stays down past its connection, and goes up with the session (ADR-0074, ADR-0143).
    @Test func aConnectionEndLeavesACommandSession() async throws {
        let recording = FakeSessionRecording()
        let inputs = FakeClientSessions()
        var router = router(sessions: inputs)
        router.recording = recording
        let peer = try await commandPeer(600, router: router)
        peer.input.began()
        await peer.input.replied()
        await peer.connectionEnded()
        processes.exit(600)

        #expect(sessionRecords.map(\.opened) == [true], "no record closes it")
        #expect(recording.entries.isEmpty)
        #expect(inputs.endedSessions.isEmpty, "the key stays down")

        let session = try #require(peer.agent.withLock { $0 }?.session)
        await router.agentSessionEnded(session)
        #expect(inputs.endedSessions == [.agent(.process(try #require(processes.owner(300))))])
        #expect(sessionRecords.map(\.opened) == [true, false])
        guard case .sessionEnded(let ended)? = recording.entries.last else {
            Issue.record("\(recording.entries)")
            return
        }
        #expect(ended == session.id)
    }

    func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(condition())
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

    // ADR-0164: `OSMates --finish-update` drains only on a Mac whose edition finishes updates without the app; the
    // sheet's finish drains in every edition.
    @Test func refusesAnUnattendedDrainWithoutTheEdition() async throws {
        var router = router()
        router.editions = Editions.over(FakeEditionSource(.free(.account)))
        let unattended = BootstrapMessages.drain(
            [:], application: "/Applications/OSMates.app", unattended: true, build: "bbbb2222")
        let refused = await router.reply(to: BootstrapRequest(name: "drain", message: unattended), from: peer(.app))

        #expect(BootstrapMessages.name(of: refused) == UpdateBootstrap.Message.refused.rawValue)
        let reason: String? = refused[UpdateBootstrap.Key.reason]
        #expect(reason?.hasPrefix("Finishing an update without the app needs OSMates Pro.") == true)
        #expect(reason?.hasSuffix("Finish the update in OSMates.") == true)
        #expect(host.drains.isEmpty, "nothing drained")

        let attended = BootstrapMessages.drain([:], application: "/Applications/OSMates.app", build: "bbbb2222")
        let drained = await router.reply(to: BootstrapRequest(name: "drain", message: attended), from: peer(.app))
        #expect(BootstrapMessages.name(of: drained) == UpdateBootstrap.Message.plan.rawValue)
        router.editions = Editions.over(FakeEditionSource(.pro()))
        _ = await router.reply(to: BootstrapRequest(name: "drain", message: unattended), from: peer(.app))
        #expect(host.drains.count == 2)
    }

    @Test func refusesAuditRequestsFromAnAgentsSession() async throws {
        let peer = try await agentPeer()
        for request in [
            DaemonRequest.auditRecords(AuditQuery()), .auditMachines, .verifyAudit, .auditExportSchedule,
            .changeAuditExportSchedule(AuditExportChange(off: true)),
        ] {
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
