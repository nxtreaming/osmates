import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesXPC

// Each program reaches osmatesd on a Mach service of its own, and osmatesd serves each request by who sent it
// (ADR-0077 point 1).
@Suite(.timeLimit(.minutes(1))) struct PeerRoleTests {
    let store = FakeMachineStore()
    let processes = FakeProcessMonitor()
    let identities = FakeCodeIdentity()
    let files = FakeHostFileSystem()
    let library: MachineLibrary
    let access: AgentAccess
    let supervisor: VirtualMachineSupervisor
    let queue: JobQueue

    init() {
        library = .fake(store: store)
        access = AgentAccess(
            store: FakePermissionStore(), identities: identities, processes: processes,
            presenter: FakeApprovalPresenter(), files: files, library: library)
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: library,
            hostNetwork: FakeHostNetwork(), processes: processes,
            access: access, processIdentifier: 1, version: "1")
        queue = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: files)
    }

    var router: Router {
        let (access, supervisor, queue, files) = (access, supervisor, queue, files)
        return Router(
            person: DaemonListener.Services(
                service: supervisor, jobs: queue, access: PersonAccess(access, machines: supervisor)),
            coordinator: supervisor,
            openAgentSession: { hello in
                let session = try await access.openSession(hello)
                let gate = AgentGate(
                    session: session, supervisor: supervisor, queue: queue, access: access, files: files)
                return DaemonListener.Services(service: gate, jobs: gate, access: gate)
            },
            networkObject: { _ in nil })
    }

    func send(_ request: DaemonRequest, from peer: Peer) async -> DaemonReply {
        await router.respond(to: .success((request, nil)), from: peer, isFirst: peer.receive()).0
    }

    // `osmates mcp` as process 500, which Claude Code (300) started.
    func agentPeer(profile: AgentProfile = .full) async -> Peer {
        processes.run(300, startedAt: Date(timeIntervalSince1970: 300), parent: 1)
        processes.run(500, startedAt: Date(timeIntervalSince1970: 500), parent: 300)
        if let client = processes.owner(300), let session = processes.owner(500) {
            identities.sign(
                client,
                as: FakeCodeIdentity.team(
                    "/usr/local/bin/claude", identifier: "com.anthropic.claude-code", team: "Q6L2SF6YDW",
                    organization: "Anthropic PBC"))
            identities.markCommandLineTool(session)
        }
        let peer = Peer(role: .commandLine)
        _ = await send(.openAgentSession(AgentSessionHello(processIdentifier: 500, profile: profile)), from: peer)
        return peer
    }

    static func refusal(_ reply: DaemonReply) -> ServiceError? {
        if case .failure(let error) = reply { error } else { nil }
    }

    @Test func workersCheckInReportAndActForThePersonButNeverAnswer() async throws {
        for request: DaemonRequest in [
            .checkIn(VirtualMachineID(), worker: 7),
            .report(WorkerReport(.running, worker: 7), machine: VirtualMachineID()),
            .record(.personTookControl, machine: VirtualMachineID()), .reportProgress(0.5, machine: VirtualMachineID()),
            .reportStep(.installingGuestAgent, worker: 7, machine: VirtualMachineID()),
        ] {
            #expect(request.allowedCallers == [.worker], "\(request)")
        }
        #expect(DaemonRequest.personControl(.pause, machine: "dev").allowedCallers.contains(.worker))
        #expect(DaemonRequest.undoAgentSession(machine: "dev").allowedCallers.contains(.worker))
        #expect(!DaemonRequest.answerApproval(ApprovalID(), .deny).allowedCallers.contains(.worker))

        let reply = await send(.checkIn(VirtualMachineID(), worker: 7), from: Peer(role: .commandLine))
        #expect(Self.refusal(reply) == .invalidInput("osmatesd does not take checkIn from the person."))
    }

    @Test func onlyTheAppListsAndAnswers() async throws {
        #expect(DaemonRequest.approvals(after: nil, wait: .zero).allowedCallers == [.app])
        #expect(DaemonRequest.answerApproval(ApprovalID(), .deny).allowedCallers == [.app])

        let fromApp = await send(.approvals(after: nil, wait: .zero), from: Peer(role: .app))
        guard case .approvals = fromApp else {
            Issue.record("The app lists the questions.")
            return
        }
        let fromCommandLine = await send(.approvals(after: nil, wait: .zero), from: Peer(role: .commandLine))
        #expect(Self.refusal(fromCommandLine) != nil)
    }

    @Test func anAgentSessionCannotReachPersonOnlyRequests() async throws {
        let peer = await agentPeer()
        #expect(peer.caller == .agent)
        for request: DaemonRequest in [
            .setPassword("x", machine: "dev"), .permissions, .changeSetting(.clipboard(.off), machine: "dev"),
            .personControl(.end, machine: "dev"), .sshEndpoint(machine: "dev", user: nil, renewHostKey: false),
            .editSnapshot(machine: "dev", snapshot: "x", SnapshotEdit(isKept: true)),
            .start(
                VirtualMachineSpec(
                    name: "x", cpuCount: 1, memorySize: 512 << 20,
                    boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/k"), commandLine: "")))),
        ] {
            guard case .notPermitted(let denial)? = Self.refusal(await send(request, from: peer)) else {
                Issue.record("\(request) reached an agent's session.")
                continue
            }
            #expect(denial.reason == .personOnly)
        }
    }

    @Test func aCommandLineSessionIsThePersonUntilItOpensASession() async throws {
        let person = Peer(role: .commandLine)
        #expect(person.caller == .person)
        _ = await send(.status, from: person)
        let late = await send(
            .openAgentSession(AgentSessionHello(processIdentifier: 500, profile: .full)), from: person)
        #expect(Self.refusal(late) == .invalidInput("An agent's session opens with the connection's first message."))
        #expect(person.caller == .person)

        let agent = await agentPeer()
        #expect(agent.caller == .agent)
    }

    @Test func aReadOnlyAgentSessionsExecIsRefusedAtTheRouter() async throws {
        let machine = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let peer = await agentPeer(profile: .readOnly)

        let reply = await send(
            .guest(
                .startProcess(GuestProcessRequest(["id"]), id: "0123456789abcdef", again: false), machine: machine.id),
            from: peer)

        #expect(
            Self.refusal(reply)
                == .notPermitted(PermissionDenial(operation: "running programs in dev", reason: .profile(.readOnly))))
    }
}
