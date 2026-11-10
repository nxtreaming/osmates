import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

// A clock a test moves.
final class TestClock: Sendable {
    private let current = Mutex(Date(timeIntervalSince1970: 2_000_000_000))

    var now: Date {
        current.withLock { $0 }
    }

    func advance(minutes: Double) {
        current.withLock { $0 = $0.addingTimeInterval(minutes * 60) }
    }
}

// osmatesd's agents' side, wired with fakes: Claude Code (300) runs `osmates mcp` (500) through zsh (400).
struct AgentWorld {
    let store = FakeMachineStore()
    let launcher = FakeWorkerLauncher()
    let processes = FakeProcessMonitor()
    let identities = FakeCodeIdentity()
    let permissions = FakePermissionStore()
    let presenter = FakeApprovalPresenter()
    let files = FakeHostFileSystem()
    let clock = TestClock()
    let control = FakeMachineControl()
    let library: MachineLibrary
    let access: AgentAccess
    let supervisor: VirtualMachineSupervisor
    let queue: JobQueue
    let updateGate: UpdateGate

    static let claude = FakeCodeIdentity.team(
        "/Users/dat/.local/share/claude/versions/2.1.296", identifier: "com.anthropic.claude-code", team: "Q6L2SF6YDW",
        organization: "Anthropic PBC")
    static let codex = FakeCodeIdentity.team(
        "/opt/homebrew/bin/codex", identifier: "codex", team: "2DC432GLL2", organization: "OpenAI OpCo, LLC")

    // `build` is what osmatesd runs and its machines record (ADR-0094); `gate` holds launches during an update.
    init(build: AppBuild? = nil, gate: UpdateGate = UpdateGate(), imageCache: ImageCacheLocation? = nil) {
        updateGate = gate
        library = .fake(store: store, appBuild: build, imageCache: imageCache)
        let clock = clock
        access = AgentAccess(
            store: permissions, identities: identities, processes: processes, presenter: presenter, files: files,
            library: library, commandLineIdentifier: FakeCodeIdentity.commandLineIdentifier,
            loginShells: { ["/opt/homebrew/bin/bash"] },
            timing: AgentAccess.Timing(appWaiting: .seconds(40), poll: .milliseconds(10)), now: { clock.now })
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: processes,
            access: access, processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)), build: build, gate: gate)
        queue = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: files, startTimeout: .seconds(5))
        files.addFolder("/Users/dat/Downloads")
        files.addFolder("/Users/dat/Documents")
    }

    // `osmates mcp` as process `process` under the client, with the profile it was registered with.
    func session(
        _ process: Int32 = 500, client: CodeSignature? = AgentWorld.claude, clientProcess: Int32 = 300,
        profile: AgentProfile = .full, reportedName: String? = "Claude Code"
    ) async throws -> AgentSession {
        processes.run(clientProcess, startedAt: Date(timeIntervalSince1970: Double(clientProcess)), parent: 1)
        try runCommandLine(process, parent: clientProcess)
        if let client, let owner = processes.owner(clientProcess) {
            identities.sign(owner, as: client)
        }
        return try await access.openSession(
            AgentSessionHello(processIdentifier: process, kind: .mcp(profile: profile, reportedName: reportedName))
        ).session
    }

    // `osmates agent` as process `process`, started by `parent`: the session is the client's above it (ADR-0143).
    func command(_ process: Int32, parent: Int32) async throws -> (session: AgentSession, isNew: Bool) {
        try runCommandLine(process, parent: parent)
        return try await access.openSession(AgentSessionHello(processIdentifier: process, kind: .command))
    }

    // A process of OSMates' command-line tool.
    func runCommandLine(_ process: Int32, parent: Int32) throws {
        processes.run(process, startedAt: Date(timeIntervalSince1970: Double(process)), parent: parent)
        identities.sign(try #require(processes.owner(process)), as: FakeCodeIdentity.commandLine)
    }

    var person: PersonAccess {
        PersonAccess(access, machines: supervisor)
    }

    func gate(_ session: AgentSession) -> AgentGate {
        AgentGate(session: session, supervisor: supervisor, queue: queue, access: access, files: files)
    }

    func machine(_ name: String = "dev") async throws -> MachineConfiguration {
        try await supervisor.createMachine(
            MachineRequest(
                name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
                display: DisplaySpec(width: 1280, height: 800)))
    }

    func run(_ machine: some ConfiguredMachine, worker: Int32 = 7) async throws {
        _ = try await supervisor.startMachine(named: machine.name)
        _ = try await supervisor.checkIn(machine.id, worker: worker, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
    }

    func facts(_ machine: some ConfiguredMachine) async throws -> MachineFacts {
        try await supervisor.facts(of: machine.name)
    }

    // Undo Agent Session as the person confirms it: to the session snapshot the machine lists last now.
    @discardableResult
    func undoAgentSession(of name: String) async throws -> RevertResult {
        let latest = try #require(
            try await library.snapshots(of: library.machine(named: name)).last { $0.session != nil })
        return try await supervisor.undoAgentSession(of: name, expecting: latest.id)
    }

    // The ticket of the question an authorization raised.
    func ticket(_ body: () async throws -> Void) async throws -> ApprovalTicket {
        do {
            try await body()
        } catch ServiceError.approvalPending(let ticket) {
            return ticket
        }
        throw TestFailure(description: "nothing was asked")
    }

    func question(_ ticket: ApprovalTicket) async throws -> ApprovalRequest {
        guard let question = try await access.approvals(after: nil, waiting: .zero).first(where: { $0.id == ticket.id })
        else { throw TestFailure(description: "no question \(ticket.id)") }
        return question
    }

    func grant(
        _ scopes: Set<AgentScope>, on target: GrantRequest.Target, to client: String = AgentWorld.claude.executable,
        for duration: GrantDuration = .day, folders: [FolderAllowance] = []
    ) async throws {
        identities.sign(file: AgentWorld.claude.executable, as: AgentWorld.claude)
        identities.sign(file: AgentWorld.codex.executable, as: AgentWorld.codex)
        _ = try await person.grant(
            GrantRequest(client: client, target: target, scopes: scopes, folders: folders, duration: duration))
    }
}
