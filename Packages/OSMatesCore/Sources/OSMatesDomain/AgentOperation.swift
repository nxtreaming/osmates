import Foundation

// What the rules need to know of a machine an agent names.
public struct MachineFacts: Hashable, Sendable {
    public var id: VirtualMachineID
    public var name: String
    public var account: String?
    public var accountIsAdministrator: Bool
    // The client key that made it, and the machine a clone came from.
    public var creator: String?
    public var origin: VirtualMachineID?
    // Every client holds on it what it holds on `origin` (ADR-0203).
    public var sharesOriginAccess: Bool
    public var shares: [SharedFolder]
    public var snapshotCount: Int

    public init(
        id: VirtualMachineID, name: String, account: String? = nil, accountIsAdministrator: Bool = false,
        creator: String? = nil, origin: VirtualMachineID? = nil, shares: [SharedFolder] = [], snapshotCount: Int = 0,
        sharesOriginAccess: Bool = false
    ) {
        self.id = id
        self.name = name
        self.account = account
        self.accountIsAdministrator = accountIsAdministrator
        self.creator = creator
        self.origin = origin
        self.sharesOriginAccess = sharesOriginAccess
        self.shares = shares
        self.snapshotCount = snapshotCount
    }

    public init(_ machine: MachineConfiguration, snapshotCount: Int = 0) {
        self.init(
            id: machine.id, name: machine.name, account: machine.account.user,
            accountIsAdministrator: machine.account.isAdministrator, creator: machine.creator,
            origin: machine.origin?.machine, shares: machine.shares, snapshotCount: snapshotCount,
            sharesOriginAccess: machine.origin?.sharesAccess == true)
    }

    public init(_ spec: VirtualMachineSpec) {
        self.init(id: spec.id, name: spec.name, shares: spec.shares ?? [])
    }

    // The account the machine records as an administrator, for the sheet's words.
    public var administrator: String? {
        accountIsAdministrator ? account : nil
    }
}

// One thing an agent's request does to one target, and what it needs for it (ADR-0077 point 3).
public struct AgentOperation: Hashable, Sendable {
    // What a profile allows, and what each MCP tool declares.
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case observe
        case readFiles = "read_files"
        case input
        case execute
        case writeFiles = "write_files"
        case snapshot
        case revert
        case start
        case stop
        case copy
        case control
        case cancel
        // Forwards ports of the Mac's loopback to the guest (ADR-0084).
        case forward
        case create
        case clone
        case run
        case delete
        // Grows a stopped machine's disk (ADR-0088).
        case growDisk = "grow_disk"
        // Narrows a machine's egress policy, or asks the person for a rule (ADR-0086, ADR-0242).
        case egress
        // Attaches or detaches a USB device of the Mac's, only in the full profile (ADR-0191).
        case usb
        // Gives a machine a new name; its host name is the person's (ADR-0235).
        case rename
    }

    public var kind: Kind
    // Nil for what needs no grant, such as a session's own job.
    public var target: PermissionTarget?
    public var scopes: Set<AgentScope>
    // The machine's lease, which the session takes when it is free.
    public var needsControl: Bool
    // Runs or types in the guest, where a share's folder of the Mac is within reach.
    public var reachesGuest: Bool
    // Asked each time, as what Undo Agent Session cannot undo.
    public var question: ApprovalSubject?

    public init(
        kind: Kind, target: PermissionTarget?, scopes: Set<AgentScope> = [], needsControl: Bool = false,
        reachesGuest: Bool = false, question: ApprovalSubject? = nil
    ) {
        self.kind = kind
        self.target = target
        self.scopes = scopes
        self.needsControl = needsControl
        self.reachesGuest = reachesGuest
        self.question = question
    }

    public var machine: VirtualMachineID? {
        if case .machine(let id) = target { id } else { nil }
    }

    // The scope that changes nothing, which a lease does not need.
    public static func observe(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(kind: .observe, target: .machine(machine.id), scopes: [.observe])
    }

    public static func readFiles(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(kind: .readFiles, target: .machine(machine.id), scopes: [.guestFiles], reachesGuest: true)
    }

    public static func writeFiles(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(
            kind: .writeFiles, target: .machine(machine.id), scopes: [.guestFiles], needsControl: true,
            reachesGuest: true)
    }

    public static func input(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(
            kind: .input, target: .machine(machine.id), scopes: [.input], needsControl: true, reachesGuest: true)
    }

    public static func execute(_ process: GuestProcessRequest, on machine: MachineFacts) -> AgentOperation {
        AgentOperation(
            kind: .execute, target: .machine(machine.id), scopes: [execution(of: process, on: machine)],
            needsControl: true, reachesGuest: true)
    }

    // Input, output, waits and signals of a process the session started, which needed its scope then.
    public static func followProcess(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(kind: .execute, target: .machine(machine.id))
    }

    public static func snapshot(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(kind: .snapshot, target: .machine(machine.id), scopes: [.snapshots], needsControl: true)
    }

    public static func revert(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(kind: .revert, target: .machine(machine.id), scopes: [.snapshots], needsControl: true)
    }

    public static func start(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(kind: .start, target: .machine(machine.id), scopes: [.lifecycle], needsControl: true)
    }

    public static func stop(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(kind: .stop, target: .machine(machine.id), scopes: [.lifecycle], needsControl: true)
    }

    // A machine the client did not make asks each time: its disks and snapshots go with it.
    public static func delete(_ machine: MachineFacts, by client: String) -> AgentOperation {
        AgentOperation(
            kind: .delete, target: .machine(machine.id), scopes: [.lifecycle], needsControl: true,
            question: machine.creator == client
                ? nil : .deleteMachine(machine: machine.id, name: machine.name, snapshots: machine.snapshotCount))
    }

    // The session's snapshot comes first, so Undo gives the disk back with its size.
    public static func growDisk(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(kind: .growDisk, target: .machine(machine.id), scopes: [.lifecycle], needsControl: true)
    }

    public static func cloneSource(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(kind: .clone, target: .machine(machine.id), scopes: [.lifecycle])
    }

    // A creation, a clone or a throwaway run makes a machine.
    public static func makeMachine(_ kind: Kind) -> AgentOperation {
        AgentOperation(kind: kind, target: .newMachines, scopes: [.lifecycle])
    }

    // A host file a request names, such as installation media, which reaches a guest.
    public static func hostFile(_ path: String, for purpose: String) -> AgentOperation {
        AgentOperation(kind: .create, target: .newMachines, question: .hostFile(path: path, purpose: purpose))
    }

    // A throwaway run's program runs in a clone of the source, which has no shares (ADR-0043).
    public static func run(_ process: GuestProcessRequest, from source: MachineFacts) -> AgentOperation {
        AgentOperation(kind: .run, target: .machine(source.id), scopes: [execution(of: process, on: source)])
    }

    // `intoMachine` is false for a throwaway run's copies, which go into its clone, not the machine.
    public static func copy(
        _ direction: CopyQuestion.Direction, on machine: MachineFacts, host: String, guest: String,
        intoMachine: Bool = true
    ) -> AgentOperation {
        AgentOperation(
            kind: .copy, target: .machine(machine.id), scopes: [.hostTransfer],
            needsControl: intoMachine && direction == .toGuest,
            question: .copy(
                CopyQuestion(
                    direction: direction, machine: machine.id, machineName: machine.name, guestPath: guest,
                    hostPath: host)))
    }

    // An agent only narrows a policy, with scope network and the lease; osmatesd refuses a wider edit as the person's.
    public static func egress(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(kind: .egress, target: .machine(machine.id), scopes: [.network], needsControl: true)
    }

    // A rule the agent asks for: the person answers each request, and only that answer adds it (ADR-0242).
    public static func egress(_ machine: MachineFacts, requesting request: EgressRequest) -> AgentOperation {
        AgentOperation(
            kind: .egress, target: .machine(machine.id), scopes: [.network], needsControl: true,
            question: .egress(
                EgressQuestion(
                    machine: machine.id, machineName: machine.name, rule: request.rule, reason: request.reason)))
    }

    // A new name for the person and other sessions to read, without the lease: the guest sees none of it (ADR-0235).
    public static func rename(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(kind: .rename, target: .machine(machine.id), scopes: [.lifecycle])
    }

    // A device of the Mac's in the guest: scope usb and the lease.
    public static func usb(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(kind: .usb, target: .machine(machine.id), scopes: [.usb], needsControl: true)
    }

    // Removing forwards needs scope network and the lease. Each request that adds one asks the person too: it puts code
    // the guest controls on a localhost port that Mac programs may trust (ADR-0084).
    public static func forward(_ machine: MachineFacts, adding: [PortForward]) -> AgentOperation {
        AgentOperation(
            kind: .forward, target: .machine(machine.id), scopes: [.network], needsControl: true,
            question: adding.isEmpty
                ? nil
                : .forward(ForwardQuestion(machine: machine.id, machineName: machine.name, forwards: adding)))
    }

    // Taking or ending the lease on purpose; the client needs a scope that changes the machine.
    public static func control(_ machine: MachineFacts) -> AgentOperation {
        AgentOperation(kind: .control, target: .machine(machine.id))
    }

    // Root, LocalSystem or an account the machine records as an administrator, or the desktop of a machine whose
    // account is one: the program can act as an administrator (ADR-0077 point 3).
    public static func execution(of process: GuestProcessRequest, on machine: MachineFacts) -> AgentScope {
        if process.runsOnDesktop {
            return machine.accountIsAdministrator ? .execAdmin : .execUser
        }
        guard let user = process.user else { return .execAdmin }
        let name = user.lowercased()
        if Self.systemAccounts.contains(name) { return .execAdmin }
        if machine.accountIsAdministrator, let account = machine.account, account.lowercased() == name {
            return .execAdmin
        }
        return .execUser
    }

    static let systemAccounts: Set<String> = ["root", "system", "localsystem", "nt authority\\system"]

    // A request to the guest agent, after osmatesd found which machine it is for.
    public static func classify(_ request: GuestRequest, on machine: MachineFacts) -> AgentOperation {
        switch request {
        // A start sent again is about the program its first start ran (ADR-0071).
        case .startProcess(_, _, true): .followProcess(machine)
        case .startProcess(let process, _, false): .execute(process, on: machine)
        case .writeInput, .readOutput, .waitForProcess, .signalProcess, .releaseProcess: .followProcess(machine)
        case .readFile, .fileStatus, .fileDigest: .readFiles(machine)
        case .writeFile: .writeFiles(machine)
        case .info, .sessionState, .loginFocus, .clipboardState, .readClipboard, .accessibilityTree: .observe(machine)
        case .stageClipboard, .setClipboard, .elementAction: .input(machine)
        }
    }

    // A job's operations, with `machine` naming the machines it names, `media` the path of a file it was handed and
    // `diffs` the folder a workspace's diff goes to when the job names none (ADR-0082 point 13).
    public static func classify(
        _ job: JobRequest, by client: String, media: String?, diffs: String,
        machine: (String) throws -> MachineFacts
    ) throws -> [AgentOperation] {
        // osmatesd names the template for agents in a request without a source once there is one (ADR-0162), and making
        // a template, the catalog's agent-linux and macos-xcode included, is the person's (ADR-0161 point 7).
        func sourceFacts(_ name: String?) throws -> MachineFacts {
            guard let name else { throw AgentOperationError.personOnly("Making the template for agents") }
            return try machine(name)
        }
        switch job {
        case .createMachine(let request) where MachineTemplate.named(request.image)?.becomesTemplate == true:
            throw AgentOperationError.personOnly("Making a template")
        case .createMachine(let request):
            let use =
                switch request.image {
                case MachineTemplate.linuxImage.id: "becomes the disk of \(request.name)"
                // An import without a name takes the one its survey suggests, after this question.
                case let image where MachineTemplate.isImport(image) && request.name.isEmpty:
                    "is imported as a new machine"
                case let image where MachineTemplate.isImport(image): "is imported as \(request.name)"
                default: "installs \(request.name)"
                }
            return [.makeMachine(.create)] + (media.map { [.hostFile($0, for: use)] } ?? [])
        case .resumeCreation(let name):
            return [.makeMachine(.create)]
                + (media.map { [.hostFile($0, for: "resumes the creation of \(name)")] } ?? [])
        case .cloneMachine(let request):
            return [.cloneSource(try sourceFacts(request.source)), .makeMachine(.clone)]
        case .deleteMachine(let name):
            return [.delete(try machine(name), by: client)]
        case .startMachine(let name, _, _):
            return [.start(try machine(name))]
        // A suspend turns the machine off as a stop does, keeping its memory (ADR-0064).
        case .suspend(let name):
            return [.stop(try machine(name))]
        case .snapshot(let name, _, _, _):
            return [.snapshot(try machine(name))]
        case .revert(let name, _):
            return [.revert(try machine(name))]
        case .execute(let name, let process, _):
            return [.execute(process, on: try machine(name))]
        case .run(let request):
            let source = try sourceFacts(request.source)
            return [.run(request.process, from: source), .makeMachine(.run)]
                + request.copiesIn.map {
                    .copy(.toGuest, on: source, host: $0.host, guest: $0.guest, intoMachine: false)
                }
                + request.copiesOut.map {
                    .copy(.toMac, on: source, host: $0.host, guest: $0.guest, intoMachine: false)
                }
                + (request.workspace.map { workspace in
                    [
                        .copy(
                            .toGuest, on: source, host: workspace.folder, guest: workspace.guestPath ?? "the workspace",
                            intoMachine: false),
                        .copy(
                            .toMac, on: source, host: request.diffOutput ?? diffs, guest: "the workspace",
                            intoMachine: false),
                    ]
                } ?? [])
        case .transfer(let transfer):
            let facts = try machine(transfer.machine)
            return [
                .copy(
                    transfer.direction == .push ? .toGuest : .toMac, on: facts, host: transfer.paths.host,
                    guest: transfer.paths.guest)
            ]
        case .clipboard(let transfer):
            let facts = try machine(transfer.machine)
            return switch transfer.direction {
            case .toGuest:
                [.input(facts)] + transfer.paths.map { .copy(.toGuest, on: facts, host: $0, guest: "the clipboard") }
            case .toMac:
                [.input(facts)] + transfer.paths.map { .copy(.toMac, on: facts, host: $0, guest: "the clipboard") }
            }
        case .compactDisk:
            throw AgentOperationError.personOnly("Compacting a disk")
        // It takes the machine off for as long as the copy runs, onto a volume the person chose (ADR-0159).
        case .moveMachine:
            throw AgentOperationError.personOnly("Moving a machine to another volume")
        // It restarts the guest with the account's password from the Keychain; an agent runs softwareupdate itself
        // after `vm_snapshot` (ADR-0133).
        case .updateMacOS:
            throw AgentOperationError.personOnly("Updating macOS")
        // It suspends BitLocker in the guest for a start, which puts the drive's key in the clear (ADR-0172).
        case .updateFirmware:
            throw AgentOperationError.personOnly("Updating a machine's firmware")
        // The images later machines start from stay where the person put them (ADR-0068).
        case .moveImageCache:
            throw AgentOperationError.personOnly("Moving the image cache")
        // A push sends a template off the Mac, and a pull makes one, which only the person makes (ADR-0161, ADR-0186).
        case .pushTemplate:
            throw AgentOperationError.personOnly("Pushing a template to a registry")
        case .pullTemplate:
            throw AgentOperationError.personOnly("Pulling a template from a registry")
        case .growDisk(let name, _):
            return [.growDisk(try machine(name))]
        case .workspacePush(let name, let request, _):
            return [
                .copy(
                    .toGuest, on: try machine(name), host: request.folder, guest: request.guestPath ?? "the workspace")
            ]
        case .workspaceDiff(let name, let output):
            return [.copy(.toMac, on: try machine(name), host: output ?? diffs, guest: "the workspace")]
        // The file is the one the client's descriptor names, asked about each time (ADR-0147 point 8).
        case .exportDisk(let request):
            return [
                .copy(
                    .toMac, on: try machine(request.machine), host: media ?? "a file of this Mac",
                    guest: "disk \(request.disk)")
            ]
        }
    }
}

// Forwards an agent asks to add, which the person answers for that request only.
public struct ForwardQuestion: Codable, Hashable, Sendable {
    public var machine: VirtualMachineID
    public var machineName: String
    public var forwards: [PortForward]

    public init(machine: VirtualMachineID, machineName: String, forwards: [PortForward]) {
        self.machine = machine
        self.machineName = machineName
        self.forwards = forwards
    }

    // "localhost:8080 on this Mac to dev's localhost:80".
    public var summary: String {
        forwards.map { forward in
            let transport = forward.transport == .udp ? " (udp)" : ""
            return "localhost:\(forward.hostPort)\(transport) on this Mac to \(machineName)'s "
                + forward.guest.endpoint(forward.guestPort)
        }.joined(separator: ", ")
    }
}

// A copy across the Mac's boundary, which asks unless an allowed folder covers it.
public struct CopyQuestion: Codable, Hashable, Sendable {
    public enum Direction: String, Codable, Hashable, Sendable, CaseIterable {
        case toGuest = "to-guest"
        case toMac = "to-mac"
    }

    public var direction: Direction
    public var machine: VirtualMachineID
    public var machineName: String
    public var guestPath: String
    public var hostPath: String
    // The resolved folder whose allowance would cover it, which osmatesd fills in.
    public var folder: String?

    public init(
        direction: Direction, machine: VirtualMachineID, machineName: String, guestPath: String, hostPath: String,
        folder: String? = nil
    ) {
        self.direction = direction
        self.machine = machine
        self.machineName = machineName
        self.guestPath = guestPath
        self.hostPath = hostPath
        self.folder = folder
    }
}

public enum AgentOperationError: Error, Equatable, Sendable {
    // Starting a spec file, a password, a setting or a share, and the like (ADR-0077 point 11).
    case personOnly(String)
}

extension AgentOperationError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .personOnly(let what): "\(what) is the person's; an agent's session cannot do it."
        }
    }
}
