import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The agents' programs OSMates has seen and what the person allowed them, for the app's Agents settings, until UI-06
// gives them a place of their own (ADR-0077 point 13).
@MainActor
@Observable
public final class AgentsModel {
    public private(set) var permissions = AgentPermissions()
    public private(set) var failure: (any Error)?
    @ObservationIgnored private let access: any AgentAccessService

    public init(access: any AgentAccessService) {
        self.access = access
    }

    public func load() async {
        do {
            permissions = try await access.permissions()
            failure = nil
        } catch {
            failure = error
        }
    }

    public func grants(of client: AgentClient) -> [PermissionGrant] {
        permissions.grants.filter { $0.clientKey == client.key }
    }

    public func name(of target: PermissionTarget) -> String? {
        switch target {
        case .machine(let id): permissions.machineNames[id]
        case .newMachines: nil
        }
    }

    // Takes back what the grant gave, on its machine, at the client's next call.
    public func revoke(_ grant: PermissionGrant) async {
        let target: RevokeRequest.Target =
            switch grant.target {
            case .machine(let id): .machine(id.description)
            case .newMachines: .newMachines
            }
        do {
            _ = try await access.revoke(RevokeRequest(client: grant.clientKey, target: target))
            await load()
        } catch {
            failure = error
        }
    }
}
