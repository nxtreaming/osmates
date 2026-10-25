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

    public init(
        clients: [KnownClient] = [], grants: [PermissionGrant] = [], questions: [ApprovalRequest] = [],
        machineNames: [VirtualMachineID: String] = [:]
    ) {
        self.clients = clients
        self.grants = grants
        self.questions = questions
        self.machineNames = machineNames
    }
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

    public init(
        client: String, target: Target, scopes: Set<AgentScope>, folders: [FolderAllowance] = [],
        duration: GrantDuration
    ) {
        self.client = client
        self.target = target
        self.scopes = scopes
        self.folders = folders
        self.duration = duration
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
