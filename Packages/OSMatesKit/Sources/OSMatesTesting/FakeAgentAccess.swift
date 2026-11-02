import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Records the grants and revokes the app sent, which fail on demand.
public final class FakeAgentAccess: AgentAccessService, Sendable {
    private struct State {
        var permissions = AgentPermissions()
        var grants: [GrantRequest] = []
        var revokes: [RevokeRequest] = []
        var profiles: [ClientProfileRequest] = []
        var failure: ServiceError?
    }

    private let state = Mutex(State())

    public init(_ permissions: AgentPermissions = AgentPermissions()) {
        state.withLock { $0.permissions = permissions }
    }

    public var permissionsShown: AgentPermissions {
        get { state.withLock { $0.permissions } }
        set { state.withLock { $0.permissions = newValue } }
    }

    public var grants: [GrantRequest] {
        state.withLock { $0.grants }
    }

    public var revokes: [RevokeRequest] {
        state.withLock { $0.revokes }
    }

    public var profiles: [ClientProfileRequest] {
        state.withLock { $0.profiles }
    }

    // Every request fails with this error; nil answers again.
    public func fail(_ error: ServiceError?) {
        state.withLock { $0.failure = error }
    }

    public func permissions() async throws -> AgentPermissions {
        try state.withLock { state in
            if let failure = state.failure { throw failure }
            return state.permissions
        }
    }

    public func grant(_ request: GrantRequest) async throws -> PermissionGrant {
        try state.withLock { state in
            if let failure = state.failure { throw failure }
            state.grants.append(request)
            return PermissionGrant(clientKey: request.client, target: .newMachines, scopes: request.scopes)
        }
    }

    public func revoke(_ request: RevokeRequest) async throws -> Int {
        try state.withLock { state in
            if let failure = state.failure { throw failure }
            state.revokes.append(request)
            return 1
        }
    }

    // The profile shows on the client it names by key.
    public func setClientProfile(_ request: ClientProfileRequest) async throws -> AgentPermissions {
        try state.withLock { state in
            if let failure = state.failure { throw failure }
            state.profiles.append(request)
            for index in state.permissions.clients.indices
            where state.permissions.clients[index].client.key == request.client {
                state.permissions.clients[index].profile = request.profile
            }
            return state.permissions
        }
    }

    public func approvals(after sequence: UInt64?, waiting wait: Duration) async throws -> [ApprovalRequest] {
        state.withLock { $0.permissions.questions }
    }

    public func answer(_ id: ApprovalID, with answer: ApprovalAnswer) async throws {}

    public func waitForApproval(_ id: ApprovalID, waiting wait: Duration) async throws -> ApprovalOutcome {
        .expired
    }

    public func machineAccess() async throws -> [MachineAccess] {
        []
    }
}
