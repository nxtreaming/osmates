import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesXPC

// An XPC session of osmates-remoted that ends while its first request awaits still runs its endings (ADR-0150).
@Suite(.timeLimit(.minutes(1))) struct DaemonListenerRemoteTests {
    enum Stage: String, CaseIterable, Sendable {
        // RemoteSessions opened the session and the router has not had it back yet.
        case opening
        // The trail records the session's opening before the hello gets its caller.
        case recording
    }

    let processes = FakeProcessMonitor()
    let files = FakeHostFileSystem()
    let launcher = FakeRemoteHelperLauncher()
    let access: AgentAccess
    let supervisor: VirtualMachineSupervisor
    let queue: JobQueue
    let remote: RemoteSessions
    let hold = Hold()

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
            store: FakeRemoteStore(settings: RemoteSettings(local: true)), access: access, launcher: launcher,
            timing: RemoteSessions.Timing(
                detached: .milliseconds(100), poll: .milliseconds(5), wakePause: .milliseconds(10)),
            sessionEnded: { await supervisor.agentSessionEnded($0) })
    }

    func router(holding stage: Stage? = nil, helperConnects: Bool = false) -> Router {
        let (access, supervisor, queue, files, remote, hold) = (access, supervisor, queue, files, remote, hold)
        let router = Router(
            person: DaemonListener.Services(
                service: supervisor, jobs: queue, access: PersonAccess(access, machines: supervisor),
                sessions: supervisor),
            coordinator: supervisor,
            openAgentSession: { _ in throw ServiceError.invalidInput("no process opens a session here") },
            networkObject: { _ in nil }, build: MessageEnvelope.testBuild, host: FakeUpdateHost(),
            restart: Restart(exit: {}), audit: HeldOpenings(holding: stage == .recording ? hold : nil),
            remote: DaemonListener.Remote(
                service: remote, helper: remote, devices: remote, deviceHelper: remote,
                pairedReference: { try await remote.pairedReference($0) },
                connect: { request, client in try await remote.connect(request, client: client) },
                clientAbove: { _ in nil },
                open: { hello in
                    let (session, info, attachment) = try await remote.open(hello)
                    if stage == .opening {
                        await hold.pass()
                    }
                    let gate = AgentGate(
                        session: session, supervisor: supervisor, queue: queue, access: access, files: files)
                    return (
                        DaemonListener.Services(
                            service: gate, jobs: gate, access: gate, sessions: gate, session: session),
                        info, { await remote.attachmentEnded(attachment) }
                    )
                },
                helperConnected: {
                    if helperConnects {
                        await hold.pass()
                    }
                    await remote.helperConnected()
                },
                helperEnded: { await remote.helperEnded() }))
        access.whenSessionEnds { await router.agentSessionEnded($0) }
        return router
    }

    // As the listener's cancellation handler does.
    func end(_ peer: Peer) async {
        peer.end()
        await peer.connectionEnded()
        await peer.runEndings()
    }

    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    @Test(arguments: Stage.allCases)
    func aSessionWhoseXPCSessionEndsWhileItOpensIsDetachedAndEnds(_ stage: Stage) async throws {
        let router = router(holding: stage)
        let created = try await remote.createRemoteToken(RemoteTokenRequest(name: "ci"))
        let hello = RemoteAgentHello(
            credential: .token(RemoteTokenDigest(of: created.secret)), era: .modern, address: "127.0.0.1:52144")
        let peer = Peer(role: .remote, sessions: supervisor)
        hold.hold()
        let opened = Task {
            await router.respond(
                to: .success((.openRemoteAgentSession(hello), nil)), from: peer, isFirst: peer.receive()
            ).0
        }
        try await hold.reached()
        await end(peer)
        hold.release()

        guard case .remoteAgentSession(let info) = await opened.value else {
            Issue.record("no session opened")
            return
        }
        #expect(try await remote.remoteConnections().map(\.attached) == [false])
        try await eventually { try await remote.remoteConnections().isEmpty }
        #expect(await access.session(.remote(info.id)) == nil)
    }

    @Test(arguments: [
        DaemonRequest.remoteHello(RemoteHelperHello(fingerprint: nil)), .remoteHelperState(after: nil, wait: .zero),
    ])
    func aHelperWhoseXPCSessionEndsWhileItConnectsIsNotRunning(_ request: DaemonRequest) async throws {
        let router = router(helperConnects: true)
        let peer = Peer(role: .remote, sessions: supervisor)
        hold.hold()
        let answered = Task {
            await router.respond(to: .success((request, nil)), from: peer, isFirst: peer.receive()).0
        }
        try await hold.reached()
        await end(peer)
        hold.release()

        guard case .remoteHelper = await answered.value else {
            Issue.record("the helper got no state")
            return
        }
        #expect(try await remote.remoteStatus().helperRunning == false)
        #expect(launcher.wakes == 1, "a helper gone while Local is on is started again")
    }
}

final class Hold: Sendable {
    private let state = Mutex<(held: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))

    func hold() {
        state.withLock { $0.held = true }
    }

    func release() {
        let waiting = state.withLock { state in
            state.held = false
            defer { state.waiting = [] }
            return state.waiting
        }
        for continuation in waiting {
            continuation.resume()
        }
    }

    func pass() async {
        await withCheckedContinuation { continuation in
            let now = state.withLock { state in
                guard state.held else { return true }
                state.waiting.append(continuation)
                return false
            }
            if now {
                continuation.resume()
            }
        }
    }

    func reached() async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while state.withLock({ $0.waiting.isEmpty }) {
            guard ContinuousClock.now < deadline else { throw ServiceError.invalidInput("nothing reached the hold") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

// The trail, whose record of a session's opening waits at `holding`.
struct HeldOpenings: AuditRecorder {
    let holding: Hold?
    let trail = FakeAuditRecorder()

    func begin(_ call: AuditCall, by actor: AuditActor, tool: AuditToolCall?) async throws -> AuditTicket? {
        try await trail.begin(call, by: actor, tool: tool)
    }

    func end(_ ticket: AuditTicket?, _ outcome: AuditOutcome, detail: [String: AuditValue]) async {
        await trail.end(ticket, outcome, detail: detail)
    }

    func session(_ actor: AuditActor, opened: Bool, detail: [String: AuditValue]) async {
        if opened {
            await holding?.pass()
        }
        await trail.session(actor, opened: opened, detail: detail)
    }

    func jobEnded(_ status: JobStatus, ticket: AuditTicket?) async {
        await trail.jobEnded(status, ticket: ticket)
    }

    func recording(_ note: RecordingNote) async {
        await trail.recording(note)
    }

    func note(_ note: AuditNote) {
        trail.note(note)
    }
}
