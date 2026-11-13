import Foundation

// `osmates code <folder> [--agent] [--vm]`: the folder as given, absolute and with its links resolved.
public struct CodeRequest: Codable, Hashable, Sendable {
    public var folder: String
    public var machine: String?
    public var agent: CodingAgent?

    public init(folder: String, machine: String? = nil, agent: CodingAgent? = nil) {
        self.folder = folder
        self.machine = machine
        self.agent = agent
    }
}

// Why `osmates code` does not open or undo a session.
public enum CodeRefusal: Error, Hashable, Sendable {
    case invalidName(String)
    case unknownMachine(String)
    case notInLibrary(String)
    case notLinux(String)
    case template(String)
    case temporary(String)
    case owned(String)
    case otherFolder(machine: String, folder: String)
    case severalMachines(folder: String, machines: [String])
    case busy(String, VirtualMachineState)
    case noMachine(folder: String)
    case noSession(String)
}

// The machine a coding agent works in for a folder: a lasting Linux machine from the template for agents, which holds
// the folder as its workspace (ADR-0163).
public enum CodeMachine {
    // Claude Code asks for 4 GB of memory, and a project's builds for room: the library's own Linux defaults.
    public static var resources: MachineResources {
        MachineTemplate.named(GuestImage.defaultID)?.defaults
            ?? MachineResources(cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30)
    }

    // The library machine `--vm` names, or the lasting Linux machine whose workspace is the folder; nil makes one.
    public static func find(for request: CodeRequest, in machines: [ListedMachine]) throws(CodeRefusal)
        -> ListedMachine?
    {
        if let name = request.machine {
            guard let machine = machine(named: name, in: machines) else { return nil }
            try check(machine, for: request)
            return machine
        }
        let holding = machines.filter { machine in
            guard let configuration = machine.configuration else { return false }
            return configuration.workspace?.folder == request.folder && configuration.operatingSystem == .linux
                && !configuration.isTemplate && !configuration.isEphemeral && configuration.owner == nil
        }
        guard holding.count <= 1 else {
            throw .severalMachines(folder: request.folder, machines: holding.map(\.status.name).sorted())
        }
        return holding.first
    }

    // `<folder>-code`, or numbered past the names machines and creations hold.
    public static func name(for folder: String, avoiding taken: Set<String>) -> String {
        let base = MachineImportName.from(URL(filePath: folder).lastPathComponent, system: .linux)
        return MachineImportName.unique(String(base.prefix(54)) + "-code", taken: taken)
    }

    // The newest snapshot an `osmates code` open took, which `--undo` returns to.
    public static func lastSession(in snapshots: [SnapshotRecord]) -> SnapshotRecord? {
        snapshots.enumerated().filter { $0.element.origin.kind == .codeSession }
            .max { ($0.element.createdAt, $0.offset) < ($1.element.createdAt, $1.offset) }?.element
    }

    // The harness of the last session, so that an open without --agent keeps it.
    public static func agent(of snapshot: SnapshotRecord?) -> CodingAgent? {
        if case .codeSession(let agent, _)? = snapshot?.origin { agent } else { nil }
    }

    // What `--undo` reverts to: the machine before its latest session.
    public static func undoTarget(
        for request: CodeRequest, machine: ListedMachine?, snapshots: [SnapshotRecord]
    ) throws(CodeRefusal) -> SnapshotRecord {
        guard let machine else {
            throw request.machine.map { .unknownMachine($0) } ?? .noMachine(folder: request.folder)
        }
        guard let session = lastSession(in: snapshots) else { throw .noSession(machine.status.name) }
        return session
    }

    // The changes that bring a machine up to `resources`, never down: the processors and memory as settings, and a
    // disk size to grow to.
    public static func sizing(of machine: some ConfiguredMachine, to resources: MachineResources = resources)
        -> (settings: [MachineSettingChange], diskSize: UInt64?)
    {
        var settings: [MachineSettingChange] = []
        if machine.cpuCount < resources.cpuCount { settings.append(.cpuCount(resources.cpuCount)) }
        if machine.memorySize < resources.memorySize { settings.append(.memorySize(resources.memorySize)) }
        return (settings, machine.diskSize < resources.diskSize ? resources.diskSize : nil)
    }

    // By name or identifier, as osmatesd finds a machine.
    public static func machine(named name: String, in machines: [ListedMachine]) -> ListedMachine? {
        machines.first { $0.status.name == name || $0.id.description.caseInsensitiveCompare(name) == .orderedSame }
    }

    // The machine `--undo` reverts: the one `--vm` names as it is, or the one holding the folder.
    public static func sessionMachine(for request: CodeRequest, in machines: [ListedMachine]) throws(CodeRefusal)
        -> ListedMachine?
    {
        if let name = request.machine {
            return machine(named: name, in: machines)
        }
        return try find(for: request, in: machines)
    }

    static func check(_ machine: ListedMachine, for request: CodeRequest) throws(CodeRefusal) {
        let name = machine.status.name
        guard let configuration = machine.configuration else { throw .notInLibrary(name) }
        guard configuration.operatingSystem == .linux else { throw .notLinux(name) }
        guard !configuration.isTemplate else { throw .template(name) }
        guard !configuration.isEphemeral else { throw .temporary(name) }
        guard configuration.owner == nil else { throw .owned(name) }
        if let workspace = configuration.workspace, workspace.folder != request.folder {
            throw .otherFolder(machine: name, folder: workspace.folder)
        }
    }
}

// One step of an open, in order.
public enum CodeStep: Hashable, Sendable {
    // A clone of the template for agents, which the job makes first when there is none (ADR-0162).
    case clone(CloneRequest)
    // The new machine's processors, memory and disk, up to `CodeMachine.resources`.
    case size
    case start
    case waitForAgent
    case pushWorkspace(WorkspaceRequest)
    // The harness's start hosts that the machine's allowlist lacks, through the ordinary egress change.
    case allowStartHosts([EgressRule])
    // Before the install: its program starts wait for the guest to trust the credential authority.
    case grantCredential(CredentialGrantRequest, allowing: [EgressRule])
    case installHarness(CodingAgent)
    // Every open takes one, after the harness is in, so that `--undo` keeps it.
    case snapshot(CodingAgent)
}

// What an open does, from the library as it is.
public struct CodeOpening: Hashable, Sendable {
    public var machine: String
    public var agent: CodingAgent
    public var steps: [CodeStep]
    public var credential: CodeCredential

    public init(machine: String, agent: CodingAgent, steps: [CodeStep], credential: CodeCredential) {
        self.machine = machine
        self.agent = agent
        self.steps = steps
        self.credential = credential
    }

    public var makesMachine: Bool {
        steps.contains { if case .clone = $0 { true } else { false } }
    }

    // `found` is `CodeMachine.find`'s, `snapshots` its snapshots, `credentials` the person's.
    public static func plan(
        _ request: CodeRequest, library: LibraryListing, found: ListedMachine?, snapshots: [SnapshotRecord],
        credentials: [CredentialSummary] = []
    ) throws(CodeRefusal) -> CodeOpening {
        let push = CodeStep.pushWorkspace(WorkspaceRequest(folder: request.folder))
        guard let found else {
            let agent = request.agent ?? .claude
            let name: String
            if let named = request.machine {
                do {
                    try MachineName.validate(named)
                } catch {
                    throw .invalidName(named)
                }
                name = named
            } else {
                let taken = Set(library.machines.map(\.status.name) + library.creations.map(\.name))
                name = CodeMachine.name(for: request.folder, avoiding: taken)
            }
            let clone = cloneRequest(named: name, library: library)
            let (starting, policy) = startHosts(of: agent, allowedIn: clone.egress ?? .open)
            // A Linux library machine runs on Virtualization.framework, and the clone's network is never open.
            let credential = CodeCredential.plan(
                for: agent, on: name, among: credentials, policy: policy, engine: .virtualization)
            let steps: [CodeStep] =
                [.clone(clone), .size, .start, push] + starting + credential.steps
                + [.installHarness(agent), .snapshot(agent)]
            return CodeOpening(machine: name, agent: agent, steps: steps, credential: credential)
        }
        try CodeMachine.check(found, for: request)
        guard let configuration = found.configuration else { throw .notInLibrary(found.status.name) }
        let agent = request.agent ?? CodeMachine.agent(of: CodeMachine.lastSession(in: snapshots)) ?? .claude
        var steps: [CodeStep] = []
        switch found.status.state {
        case .running, .starting: steps.append(.waitForAgent)
        // An offline machine's start says which volume to attach.
        case .stopped, .failed, .suspended, .offline: steps.append(.start)
        case .paused, .stopping: throw .busy(found.status.name, found.status.state)
        }
        if configuration.workspace == nil {
            steps.append(push)
        }
        let (starting, policy) = startHosts(of: agent, allowedIn: configuration.egressPolicy)
        let credential = CodeCredential.plan(
            for: agent, on: found.status.name, among: credentials, policy: policy, engine: configuration.engine)
        steps += starting + credential.steps + [.installHarness(agent), .snapshot(agent)]
        return CodeOpening(machine: found.status.name, agent: agent, steps: steps, credential: credential)
    }

    // Only an allowlist lacks them; the policy is the one the credential's plan then sees.
    static func startHosts(of agent: CodingAgent, allowedIn policy: EgressPolicy) -> ([CodeStep], EgressPolicy) {
        guard policy.mode == .allowlist else { return ([], policy) }
        let missing = agent.startHosts.filter { !policy.allows(CredentialHost(name: $0)) }.compactMap {
            try? EgressRule($0)
        }
        guard !missing.isEmpty else { return ([], policy) }
        return ([.allowStartHosts(missing)], EgressEdit.allow(missing).applied(to: policy))
    }

    // Lasting, with no share and the clipboard off, and the agent sandbox's network from the first start: the
    // template's network as the preset narrows it, and a creation's, which is open, when there is no template yet.
    static func cloneRequest(named name: String, library: LibraryListing) -> CloneRequest {
        let template = AgentTemplate.newest(in: library.machines.compactMap(\.configuration))
        let egress = MachinePreset.agentSandbox.egress(from: template?.egressPolicy ?? .open).policy
        return CloneRequest(source: nil, name: name, clipboard: .off, shares: [], muted: true, egress: egress)
    }
}

// The person's credential for the harness's API key, which stays in the Mac's Keychain once granted (ADR-0160).
public enum CodeCredential: Hashable, Sendable {
    case grant(CredentialGrantRequest, allowing: [EgressRule])
    // A grant the person made for another time, with its grant on the machine alone.
    case kept(CredentialSummary)
    case none(name: String)
    case unusable(credential: String, CodeCredentialProblem)
    case failed(String)

    // Variables compare without case, as osmatesd compares them.
    public static func plan(
        for agent: CodingAgent, on machine: String, among credentials: [CredentialSummary], policy: EgressPolicy,
        engine: VirtualMachineEngineKind
    ) -> CodeCredential {
        let variable = agent.apiKeyVariable.uppercased()
        let holding = credentials.filter { $0.variable?.uppercased() == variable }
        let grantedHere = holding.filter { $0.grants.contains { $0.machine == machine } }
        let chosen =
            grantedHere.first { $0.grants.contains { $0.machine == machine && $0.active } } ?? grantedHere.first
            ?? holding.first { $0.uses.contains { carries($0, for: agent) } }
        guard var credential = chosen else {
            if let first = holding.first { return .unusable(credential: first.name, .notForHarness) }
            if let other = credentials.first(where: { summary in summary.uses.contains { carries($0, for: agent) } }) {
                return .unusable(credential: other.name, .otherVariable(other.variable))
            }
            return .none(name: MachineImportName.unique(agent.credentialName, taken: Set(credentials.map(\.name))))
        }
        credential.grants = credential.grants.filter { $0.machine == machine }
        let grant = credential.grants.first
        // A renewal would replace the time and clones the person chose.
        if let grant, grant.active, !hasStandardLifetime(grant) {
            return .kept(credential)
        }
        guard policy.mode != .blocked else { return .unusable(credential: credential.name, .blocked) }
        let host = agent.apiKeyUse.host
        var allowing: [EgressRule] = []
        if credential.uses.contains(where: { carries($0, for: agent) }), policy.mode == .allowlist,
            !policy.allows(host),
            let rule = try? EgressRule(host.name)
        {
            allowing.append(rule)
        }
        if let problem = EgressEdit.allow(allowing).applied(to: policy).grantProblem(
            for: credential.uses, engine: engine)
        {
            return .unusable(credential: credential.name, .refused(problem))
        }
        let request = CredentialGrantRequest(
            credential: credential.name, machine: machine, includesClones: grant?.includesClones ?? false)
        return .grant(request, allowing: allowing)
    }

    // The header's name compares without case (RFC 9110 5.1).
    static func carries(_ use: CredentialUse, for agent: CodingAgent) -> Bool {
        let wanted = agent.apiKeyUse
        guard use.host == wanted.host else { return false }
        switch (use.place, wanted.place) {
        case (.header(let field, let prefix), .header(let wantedField, let wantedPrefix)):
            return field.lowercased() == wantedField.lowercased() && prefix == wantedPrefix
        default:
            return use.place == wanted.place
        }
    }

    static func hasStandardLifetime(_ grant: CredentialGrantSummary) -> Bool {
        guard case .at(let end) = grant.expiry else { return false }
        return end.timeIntervalSince(grant.grantedAt).rounded() == CredentialExpiry.standard.timeInterval
    }

    var steps: [CodeStep] {
        guard case .grant(let request, let allowing) = self else { return [] }
        return [.grantCredential(request, allowing: allowing)]
    }
}

public enum CodeCredentialProblem: Hashable, Sendable {
    case otherVariable(String?)
    case notForHarness
    case blocked
    case refused(CredentialGrantProblem)
}

// What an open made ready, which `--json` prints in place of the terminal.
public struct CodeSession: Codable, Hashable, Sendable {
    public var machine: String
    public var madeMachine: Bool
    public var agent: CodingAgent
    public var folder: String
    public var guestPath: String
    // The snapshot `osmates code --undo` returns to.
    public var snapshot: SnapshotRecord
    public var egress: EgressPolicy
    // Folders of this Mac the machine sees besides its workspace's copy; none for a machine `osmates code` made.
    public var shares: [SharedFolder]
    // With its grant on this machine alone.
    public var credential: CredentialSummary?
    // `osmates ssh` with these arguments opens the session.
    public var terminal: [String]

    public init(
        machine: String, madeMachine: Bool, agent: CodingAgent, folder: String, guestPath: String,
        snapshot: SnapshotRecord, egress: EgressPolicy, shares: [SharedFolder], credential: CredentialSummary? = nil,
        terminal: [String]
    ) {
        self.machine = machine
        self.madeMachine = madeMachine
        self.agent = agent
        self.folder = folder
        self.guestPath = guestPath
        self.snapshot = snapshot
        self.egress = egress
        self.shares = shares
        self.credential = credential
        self.terminal = terminal
    }
}

// The session's terminal: ssh with a terminal, a login shell for the account's own settings, in the workspace.
public enum CodeTerminal {
    // `environment` comes after the login shell's profile, so that a placeholder replaces a key kept there.
    public static func sshArguments(
        agent: CodingAgent, guestPath: String, arguments: [String], environment: [String: String] = [:]
    ) -> [String] {
        let harness = ([agent.command] + arguments.map(SSHConfiguration.shellQuoted)).joined(separator: " ")
        var inner = "export PATH=\"$HOME/.local/bin:$PATH\"; "
        if !environment.isEmpty {
            let assignments = environment.sorted { $0.key < $1.key }.map { name, value in
                "\(name)=\(SSHConfiguration.shellQuoted(value))"
            }
            inner += "export \(assignments.joined(separator: " ")); "
        }
        inner += "cd \(SSHConfiguration.shellQuoted(guestPath)) && exec \(harness)"
        return ["-t", "exec \"$SHELL\" -l -c \(SSHConfiguration.shellQuoted(inner))"]
    }

    // An ssh session is no program osmatesd starts, so it gets no grant's variables (ADR-0160 point 4).
    public static func environment(agent: CodingAgent, placeholder: String) -> [String: String] {
        [agent.apiKeyVariable: placeholder, Credential.trustFileVariable: GuestTrustFile.path(for: .linux)]
    }

    // `osmates ssh <machine> -- <arguments>`, for a person to paste.
    public static func command(machine: String, sshArguments: [String]) -> String {
        (["osmates", "ssh", machine, "--"] + sshArguments.map(SSHConfiguration.shellQuoted)).joined(separator: " ")
    }
}
