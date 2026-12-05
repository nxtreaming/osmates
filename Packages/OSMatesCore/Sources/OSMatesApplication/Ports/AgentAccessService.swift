import Foundation
import OSMatesDomain

// Permissions, questions and what a session may do (ADR-0077). The person reads and changes grants; only the app
// lists and answers questions; an agent's session waits for its own questions and reads its own access.
public protocol AgentAccessService: Sendable {
    func permissions() async throws -> AgentPermissions
    // `client` is a client's key, its name or a path to its executable.
    func grant(_ request: GrantRequest) async throws -> PermissionGrant
    // Returns how many grants changed.
    func revoke(_ request: RevokeRequest) async throws -> Int
    // The person's bound on every session of a client (ADR-0143); returns what the person sees then.
    func setClientProfile(_ request: ClientProfileRequest) async throws -> AgentPermissions
    // Questions after `sequence`, open or answered, waiting up to `wait` for the first.
    func approvals(after sequence: UInt64?, waiting wait: Duration) async throws -> [ApprovalRequest]
    func answer(_ id: ApprovalID, with answer: ApprovalAnswer) async throws
    func waitForApproval(_ id: ApprovalID, waiting wait: Duration) async throws -> ApprovalOutcome
    // What this session's client may do with each machine.
    func machineAccess() async throws -> [MachineAccess]
}

// What the person sees of agents: the clients, the grants and the questions open now.
public struct AgentPermissions: Codable, Hashable, Sendable {
    public var clients: [KnownClient]
    public var grants: [PermissionGrant]
    public var questions: [ApprovalRequest]
    // Names of the machines grants and questions name, by identifier.
    public var machineNames: [VirtualMachineID: String]
    // What each machine's creator may do on it by having made it (ADR-0107 point 5).
    public var creatorAccess: [CreatorAccess]

    public init(
        clients: [KnownClient] = [], grants: [PermissionGrant] = [], questions: [ApprovalRequest] = [],
        machineNames: [VirtualMachineID: String] = [:], creatorAccess: [CreatorAccess] = []
    ) {
        self.clients = clients
        self.grants = grants
        self.questions = questions
        self.machineNames = machineNames
        self.creatorAccess = creatorAccess
    }
}

// A machine an agent's client made, and what that gives it now: on an original, every scope but copies with the Mac
// and the network while the client may create machines; on a clone, what it may do on the origin.
public struct CreatorAccess: Codable, Hashable, Sendable {
    public var machine: VirtualMachineID
    // The client's key.
    public var client: String
    public var scopes: Set<AgentScope>
    public var origin: VirtualMachineID?

    public init(machine: VirtualMachineID, client: String, scopes: Set<AgentScope>, origin: VirtualMachineID? = nil) {
        self.machine = machine
        self.client = client
        self.scopes = scopes
        self.origin = origin
    }
}

// `guest` names the programs in the machine a grant or a revocation targets, never a program called so, which its key
// or path names instead (ADR-0131).
public enum GuestClient {
    public static let name = "guest"
}

public struct GrantRequest: Codable, Hashable, Sendable {
    public enum Target: Codable, Hashable, Sendable {
        case machine(String)
        case newMachines
    }

    public var client: String
    public var target: Target
    public var scopes: Set<AgentScope>
    public var folders: [FolderAllowance]
    // Session is not offered here: only a question names a session.
    public var duration: GrantDuration
    // Takes the place of every grant the client has on the target, its session grants too, instead of adding to them.
    public var replacing: Bool

    public init(
        client: String, target: Target, scopes: Set<AgentScope>, folders: [FolderAllowance] = [],
        duration: GrantDuration, replacing: Bool = false
    ) {
        self.client = client
        self.target = target
        self.scopes = scopes
        self.folders = folders
        self.duration = duration
        self.replacing = replacing
    }

    // The grants that let a client go ahead, as `osmates agents allow` makes them: that command gives all its folders
    // one mode, so a folder of the other mode takes a second grant of host_transfer.
    public static func allowing(_ ahead: AllowAhead) -> [GrantRequest] {
        let target: Target =
            switch ahead.target {
            case .machine(let id): .machine(id.description)
            case .newMachines: .newMachines
            }
        let modes = [ahead.folders.filter(\.readOnly), ahead.folders.filter { !$0.readOnly }].filter { !$0.isEmpty }
        return (modes.isEmpty ? [[]] : modes).enumerated().map { index, folders in
            GrantRequest(
                client: ahead.client, target: target, scopes: index == 0 ? ahead.scopes : [.hostTransfer],
                folders: folders, duration: ahead.duration)
        }
    }
}

// `client` as a grant names it: its key, a name only one client has, or the path of its executable.
public struct ClientProfileRequest: Codable, Hashable, Sendable {
    public var client: String
    public var profile: AgentProfile

    public init(client: String, profile: AgentProfile) {
        self.client = client
        self.profile = profile
    }
}

public struct RevokeRequest: Codable, Hashable, Sendable {
    public enum Target: Codable, Hashable, Sendable {
        case everything
        case machine(String)
        case newMachines
    }

    public var client: String
    public var target: Target
    // No scopes revokes them all.
    public var scopes: Set<AgentScope>

    public init(client: String, target: Target = .everything, scopes: Set<AgentScope> = []) {
        self.client = client
        self.target = target
        self.scopes = scopes
    }
}
