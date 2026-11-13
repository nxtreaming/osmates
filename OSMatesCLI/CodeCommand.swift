import ArgumentParser
import Darwin
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesXPC

// `osmates code`: a coding agent in a lasting Linux machine of its own, on a copy of a folder (ADR-0163).
struct CodeCommand: AsyncParsableCommand, JSONCommand, CommandExitStatuses {
    static let exitStatuses = [ExitStatus.ssh]
    static let alternativeFlag: String? = "undo"

    static let configuration = CommandConfiguration(
        commandName: "code",
        abstract: "Open a coding agent in a Linux machine of its own, on a copy of a folder.",
        discussion: """
            The first open of a folder makes a machine for it from the template for agents, named after the folder: \
            Debian with 4 CPUs, 4 GiB of memory and a 32 GiB disk, no shared folder, the clipboard off, and the \
            agent sandbox's network allowlist: package registries, GitHub and AI model APIs, not this Mac or your \
            local network. The folder goes in as the machine's workspace, a copy in the account's home and never a \
            share, so the machine sees no other file of this Mac. Each open starts the machine when it is stopped, \
            installs the harness with npm when it is missing, takes a snapshot, and opens the harness in the \
            workspace through `osmates ssh`; arguments after -- go to the harness. With a credential whose variable \
            is ANTHROPIC_API_KEY or OPENAI_API_KEY and that goes to the vendor's API, each open grants it to the \
            machine for 24 hours, allowing the API's host; a grant you made for another time stays as it is. The \
            harness gets a placeholder, and the key stays in your Keychain. \
            Without one, the harness keeps your API key or sign-in inside the machine, and the command says how to \
            add one. Once the harness ends, `osmates workspace diff <machine>` takes its changes back \
            as a git patch, with a report of what in it can run on this Mac. The machine keeps running; `osmates vm \
            stop` stops it. --undo returns the machine to its latest open's snapshot: what the session changed, in \
            the workspace and outside it, is gone. --vm names another library machine, or a new one's name; one \
            that holds another folder's workspace is refused. With --json nothing opens: the command prints the \
            session, whose `terminal` is what `osmates ssh <machine> --` takes. This command exits with ssh's \
            status.
            """)

    @Argument(help: "The folder the agent works on.", completion: .directory)
    var folder: String?

    @Option(help: "The harness: claude (Claude Code) or codex (Codex CLI); the last session's, else claude.")
    var agent: AgentArgument?

    @Option(
        name: .customLong("vm"),
        help: ArgumentHelp("The machine to use or make; by default the one holding the folder.", valueName: "machine"))
    var machine: String?

    @Flag(help: "Return the machine to before its latest session instead of opening one.")
    var undo = false

    @OptionGroup var output: JSONOutput<CodeSession, RevertResult>

    @Argument(parsing: .postTerminator, help: "Arguments for the harness, after --.")
    var arguments: [String] = []

    func validate() throws {
        if undo {
            guard folder != nil || machine != nil else { throw ValidationError("Name the folder or --vm.") }
            guard agent == nil, arguments.isEmpty else {
                throw ValidationError("--undo takes no --agent and no arguments for the harness.")
            }
        } else {
            guard folder != nil else { throw ValidationError("Name the folder, such as: osmates code .") }
        }
    }

    func run() async throws {
        let service = makeService()
        let request = CodeRequest(
            folder: folder.map(VirtualMachineCommand.Copy.absolute) ?? "", machine: machine, agent: agent?.agent)
        if undo {
            try await undo(request, in: service)
            return
        }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: request.folder, isDirectory: &isFolder), isFolder.boolValue else {
            throw ValidationError("\(request.folder) is not a folder.")
        }
        let (session, credential, allowed) = try await open(request, in: service)
        if output.json {
            try output.printJSON(session)
            return
        }
        for line in summary(of: session, credential: credential, allowed: allowed) {
            printNow(line)
        }
        let endpoint = try await service.sshEndpoint(of: session.machine, user: nil, renewHostKey: false)
        let status = try Self.runSSH(SSHCommand.arguments(to: endpoint, user: nil, session.terminal))
        printNow(
            "Take the changes with `osmates workspace diff \(session.machine)`: a git patch, and a report of what "
                + "in it can run on this Mac. \(session.machine) keeps running; `osmates vm stop \(session.machine)` "
                + "stops it."
        )
        if status != 0 { throw ExitCode(status) }
    }

    // `allowed` is what the open added to the machine's network access, which stays when the grant fails.
    private func open(_ request: CodeRequest, in service: XPCVirtualMachineService) async throws
        -> (CodeSession, CodeCredential, allowed: [EgressRule])
    {
        let listing = try await service.library()
        var opening: CodeOpening
        let found: ListedMachine?
        var snapshots: [SnapshotRecord] = []
        do {
            found = try CodeMachine.find(for: request, in: listing.machines)
            if let found {
                snapshots = try await service.snapshots(of: found.status.name, includingReclaimableBytes: false)
                    .map(\.record)
            }
            let credentials = try await Self.credentials(from: service)
            opening = try CodeOpening.plan(
                request, library: listing, found: found, snapshots: snapshots, credentials: credentials.list)
            if let failure = credentials.failure {
                opening.credential = .failed(failure)
            }
        } catch let refusal as CodeRefusal {
            throw CommandLineFailure.refused(CodeCommandLine.refusal(refusal))
        }
        let name = opening.machine
        var made: MachineDetails?
        var snapshot: SnapshotRecord?
        var pushed = false
        var granted: CredentialSummary?
        if case .kept(let summary) = opening.credential {
            granted = summary
        }
        var allowed: [EgressRule] = []
        do {
            for step in opening.steps {
                switch step {
                case .clone(let clone):
                    progress("Making \(name) from the template for agents for \(request.folder).")
                    let job = try await service.startJob(.cloneMachine(clone))
                    guard case .machine(let machine) = try result(of: try await follow(job, in: service, quiet: quiet))
                    else { throw CommandLineFailure.explained(Explanation(problem: "Job \(job.id) made no machine.")) }
                    made = machine
                case .size:
                    guard let made else { continue }
                    let (settings, diskSize) = CodeMachine.sizing(of: made)
                    for setting in settings {
                        _ = try await service.change(setting, of: name)
                    }
                    if let diskSize {
                        let job = try await service.startJob(.growDisk(machine: name, size: diskSize))
                        _ = try result(of: try await follow(job, in: service, quiet: quiet))
                    }
                case .start:
                    progress("Starting \(name).")
                    let job = try await service.startJob(
                        .startMachine(name: name, readiness: .agent, options: StartOptions(opensWindow: false)))
                    _ = try result(of: try await follow(job, in: service, quiet: quiet))
                case .waitForAgent:
                    guard let found else { continue }
                    _ = try await service.waitForGuest(found.id, rule: .exec, firstNote: .seconds(5)) { silence in
                        guard let silence else { return }
                        printError("osmates: waiting for \(name)'s guest agent: \(silence)")
                    }
                case .pushWorkspace(let workspace):
                    let job = try await service.startJob(
                        .workspacePush(machine: name, request: workspace, replace: false))
                    _ = try result(of: try await follow(job, in: service, quiet: quiet))
                    pushed = true
                case .allowStartHosts(let rules):
                    _ = try await service.change(.egress(.allow(rules)), of: name)
                    allowed += rules
                case .grantCredential(let grant, let allowing):
                    do {
                        if !allowing.isEmpty {
                            _ = try await service.change(.egress(.allow(allowing)), of: name)
                            allowed += allowing
                        }
                        var summary = try await service.grantCredential(grant)
                        summary.grants = summary.grants.filter { $0.machine == name }
                        granted = summary.grants.isEmpty ? nil : summary
                    } catch let error where !(error is CancellationError) {
                        opening.credential = .failed(Explanation(error).description)
                    }
                    if granted == nil, case .grant = opening.credential {
                        opening.credential = .failed("osmatesd lists no grant of \(grant.credential) on \(name).")
                    }
                case .installHarness(let agent):
                    guard let account = try await service.info(of: name).configuration?.account.user, !account.isEmpty
                    else {
                        throw CommandLineFailure.explained(
                            Explanation(problem: "\(name) has no account to install into."))
                    }
                    try await runScript(CodingAgent.systemScript, as: nil, in: name, service: service, doing: agent)
                    try await runScript(agent.accountScript, as: account, in: name, service: service, doing: agent)
                case .snapshot(let agent):
                    snapshot = try await service.snapshotCodeSession(of: name, agent: agent)
                }
            }
        } catch {
            // A machine this open made goes with the failure while it holds nothing yet, so the next open makes one.
            if let made, !pushed {
                try? await service.stop(made.id, force: true)
                if (try? await service.deleteMachine(named: made.name)) != nil {
                    progress("Deleted \(made.name), which this open made.")
                }
            }
            throw error
        }
        let configuration = try await service.info(of: name).configuration
        guard let snapshot, let configuration, let workspace = configuration.workspace else {
            throw CommandLineFailure.explained(Explanation(problem: "\(name) has no workspace after the open."))
        }
        let environment = granted?.grants.first.map {
            CodeTerminal.environment(agent: opening.agent, placeholder: $0.placeholder)
        }
        let session = CodeSession(
            machine: name, madeMachine: opening.makesMachine, agent: opening.agent, folder: request.folder,
            guestPath: workspace.guestPath, snapshot: snapshot, egress: configuration.egressPolicy,
            shares: configuration.shares, credential: granted,
            terminal: CodeTerminal.sshArguments(
                agent: opening.agent, guestPath: workspace.guestPath, arguments: arguments,
                environment: environment ?? [:]))
        return (session, opening.credential, allowed)
    }

    private static func credentials(from service: XPCVirtualMachineService) async throws
        -> (list: [CredentialSummary], failure: String?)
    {
        do {
            return (try await service.credentials(), nil)
        } catch let error where !(error is CancellationError) {
            return ([], Explanation(error).description)
        }
    }

    // The script's output reaches this command's standard error.
    private func runScript(
        _ script: String, as user: String?, in machine: String, service: XPCVirtualMachineService,
        doing agent: CodingAgent
    ) async throws {
        let process = GuestProcessRequest(["/bin/sh", "-c", script], user: user, timeout: .seconds(1800))
        let job = try await service.startJob(.execute(machine: machine, process: process, input: nil))
        async let streamed: Void = stream(job.id, from: service, output: .standardError)
        let status = try await follow(job, in: service, quiet: quiet)
        try await streamed
        guard case .process(let exit) = try result(of: status), exit.exitCode == 0 else {
            throw CommandLineFailure.explained(
                Explanation(problem: "Installing \(agent.title) in \(machine) failed; what it printed is above."))
        }
    }

    private func undo(_ request: CodeRequest, in service: XPCVirtualMachineService) async throws {
        let listing = try await service.library()
        let target: SnapshotRecord
        let name: String
        do {
            let found = try CodeMachine.sessionMachine(for: request, in: listing.machines)
            var snapshots: [SnapshotRecord] = []
            if let found {
                snapshots = try await service.snapshots(of: found.status.name, includingReclaimableBytes: false)
                    .map(\.record)
            }
            target = try CodeMachine.undoTarget(for: request, machine: found, snapshots: snapshots)
            name = found?.status.name ?? ""
        } catch let refusal as CodeRefusal {
            throw CommandLineFailure.refused(CodeCommandLine.refusal(refusal))
        }
        let result = try await service.revert(name, to: target.id.uuidString)
        if output.json {
            try output.printJSON(alternative: result)
            return
        }
        printNow(
            "\(name) is back to \"\(target.name)\": what its session changed, in the workspace and outside it, is "
                + "gone. It is \(result.status.state.rawValue).")
        if let saved = result.savedBefore {
            printNow("The machine as it was is snapshot \"\(saved.name)\" (\(saved.id)).")
        } else if let reason = result.notSavedBecause {
            printNow("Nothing was saved first: \(reason)")
        }
    }

    private func summary(of session: CodeSession, credential: CodeCredential, allowed: [EgressRule]) -> [String] {
        var lines = [
            "\(session.agent.title) in \(session.machine), on a copy of \(session.folder) at \(session.guestPath)."
        ]
        if session.madeMachine {
            lines.append("\(session.machine) is a Debian machine of its own; it stays after this session.")
        }
        lines.append(
            "Took snapshot \"\(session.snapshot.name)\": `osmates code --undo \(session.folder)` returns "
                + "\(session.machine) to it.")
        lines += CodeCommandLine.network(session.egress, machine: session.machine, agent: session.agent)
        lines += CodeCommandLine.credentials(
            credential, granted: session.credential, allowed: allowed, agent: session.agent, machine: session.machine)
        if let shares = CodeCommandLine.shares(session.shares, machine: session.machine) {
            lines.append(shares)
        }
        return lines
    }

    private var quiet: Bool { output.json }

    private func progress(_ line: String) {
        if !quiet { printError(line) }
    }

    // ssh in this terminal until it ends, as `osmates ssh` runs it, and its status. This command ignores Control-C
    // and Control-\ meanwhile, as system(3) does. ssh gets only standard input, output and error, every signal at its
    // default and none blocked: the pool thread that spawns it blocks SIGTERM, SIGINT and SIGHUP.
    static func runSSH(_ arguments: [String]) throws -> Int32 {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for descriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
            posix_spawn_file_actions_addinherit_np(&actions, descriptor)
        }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var defaults = sigset_t()
        sigfillset(&defaults)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)
        posix_spawnattr_setflags(
            &attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        let interrupt = signal(SIGINT, SIG_IGN)
        let quit = signal(SIGQUIT, SIG_IGN)
        defer {
            signal(SIGINT, interrupt)
            signal(SIGQUIT, quit)
        }
        let pointers = arguments.map { strdup($0) } + [nil]
        defer {
            for pointer in pointers { free(pointer) }
        }
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, "/usr/bin/ssh", &actions, &attributes, pointers, environ)
        guard spawned == 0 else {
            throw CommandLineFailure.explained(
                Explanation(problem: "/usr/bin/ssh could not be run: \(String(cString: strerror(spawned)))."))
        }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 {
            guard errno == EINTR else {
                throw CommandLineFailure.explained(
                    Explanation(problem: "ssh could not be waited for: \(String(cString: strerror(errno)))."))
            }
        }
        // wait(2)'s WIFEXITED and WEXITSTATUS, which Swift does not import, or 128 plus the signal.
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }
}

struct AgentArgument: ExpressibleByArgument {
    var agent: CodingAgent

    init?(argument: String) {
        guard let agent = CodingAgent(rawValue: argument) else { return nil }
        self.agent = agent
    }

    static var allValueStrings: [String] { CodingAgent.allCases.map(\.rawValue) }
}
