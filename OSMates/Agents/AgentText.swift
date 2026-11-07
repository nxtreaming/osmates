import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation

// The app's words of agents that its other windows still call; the words Permissions and the Agent Question window
// share live in OSMatesInterface's AgentWords (ADR-0155 point 7).
enum AgentText {
    static func name(_ client: AgentClient) -> String {
        AgentWords.name(client)
    }

    static func summary(_ subject: ApprovalSubject) -> String {
        AgentWords.summary(subject)
    }

    static func forward(_ forward: PortForward) -> String {
        AgentWords.forward(forward)
    }

    static func macPath(_ path: String) -> String {
        AgentWords.macPath(path)
    }

    static func row(_ row: PermissionsModel.TargetRow) -> String {
        AgentWords.row(row)
    }

    static func creator(_ access: CreatorAccess, names: [VirtualMachineID: String]) -> String {
        AgentWords.creator(access, names: names)
    }

    // An Agents destination's name, as the library's sidebar gives it.
    static func section(_ item: SidebarItem) -> String {
        LibraryWords.title(of: item) ?? ""
    }

    static func profile(_ profile: AgentProfile) -> String {
        switch profile {
        case .full: String(localized: "Full")
        case .operator: String(localized: "Operator")
        case .readOnly: String(localized: "Read Only")
        }
    }
}
