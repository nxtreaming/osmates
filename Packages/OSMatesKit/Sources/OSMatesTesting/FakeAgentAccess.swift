import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Records the grants and revokes the app sent, which fail on demand. A revoke changes what it lists, as osmatesd's
// does, folders going with copies; a grant does not.
public final class FakeAgentAccess: AgentAccessService, Sendable {
    private struct State {
        var permissions = AgentPermissions()
        var grants: [GrantRequest] = []
        var revokes: [RevokeRequest] = []
        var profiles: [ClientProfileRequest] = []
        var failure: ServiceError?
        var grantFailure: ServiceError?
        var holdsReads = false
        var heldReads: [CheckedContinuation<Void, Never>] = []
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

    // Only grants fail, so a Save's revoke goes through and its grant does not.
    public func failGrants(_ error: ServiceError?) {
        state.withLock { $0.grantFailure = error }
    }

    // While true, a read waits until `releaseRead()`; reads already waiting go on waiting once it is false.
    public var holdsReads: Bool {
        get { state.withLock { $0.holdsReads } }
        set { state.withLock { $0.holdsReads = newValue } }
    }

    public var heldReads: Int {
        state.withLock { $0.heldReads.count }
    }

    // The read that waited longest goes on.
    public func releaseRead() {
        let held = state.withLock { $0.heldReads.isEmpty ? nil : $0.heldReads.removeFirst() }
        held?.resume()
    }

    public func permissions() async throws -> AgentPermissions {
        await withCheckedContinuation { continuation in
            let goesOn = state.withLock { state in
                guard state.holdsReads else { return true }
                state.heldReads.append(continuation)
                return false
            }
            if goesOn {
                continuation.resume()
            }
        }
        return try state.withLock { state in
            if let failure = state.failure { throw failure }
            return state.permissions
        }
    }

    public func grant(_ request: GrantRequest) async throws -> PermissionGrant {
        try state.withLock { state in
            if let failure = state.failure ?? state.grantFailure { throw failure }
            state.grants.append(request)
            return PermissionGrant(clientKey: request.client, target: .newMachines, scopes: request.scopes)
        }
    }

    public func revoke(_ request: RevokeRequest) async throws -> Int {
        try state.withLock { state in
            if let failure = state.failure { throw failure }
            state.revokes.append(request)
            var count = 0
            for index in state.permissions.grants.indices
            where Self.matches(state.permissions.grants[index], request) {
                state.permissions.grants[index].scopes =
                    request.scopes.isEmpty ? [] : state.permissions.grants[index].scopes.subtracting(request.scopes)
                if !state.permissions.grants[index].scopes.contains(.hostTransfer) {
                    state.permissions.grants[index].folders = []
                }
                count += 1
            }
            state.permissions.grants.removeAll { $0.scopes.isEmpty && !$0.needsConfirmation }
            return count
        }
    }

    private static func matches(_ grant: PermissionGrant, _ request: RevokeRequest) -> Bool {
        guard grant.clientKey == request.client else { return false }
        guard request.scopes.isEmpty || !grant.scopes.isDisjoint(with: request.scopes) else { return false }
        switch (request.target, grant.target) {
        case (.everything, _), (.newMachines, .newMachines): return true
        case (.machine(let id), .machine(let machine)): return machine.description == id
        default: return false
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
