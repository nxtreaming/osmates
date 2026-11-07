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

    static func profileDetail(_ profile: AgentProfile) -> String {
        switch profile {
        case .full: String(localized: "Uses machines, and creates, clones, deletes and runs throwaway ones.")
        case .operator: String(localized: "Uses the machines there are, without creating or deleting any.")
        case .readOnly: String(localized: "Looks at machines and reads their files, without changing anything.")
        }
    }

    static func state(_ state: AgentApp.State) -> String {
        switch state {
        case .notConnected: String(localized: "Not Connected")
        case .connected(let profile): String(localized: "Connected with \(Self.profile(profile)) tools")
        case .connectedToAnother: String(localized: "Connected to Another Copy of OSMates")
        case .unreadable: String(localized: "Settings Can’t Be Read")
        }
    }

    static func nextStep(_ step: AgentApp.NextStep, app: String) -> String {
        switch step {
        case .newSession: String(localized: "Then start a new \(app) session.")
        case .restart: String(localized: "Then restart \(app).")
        case .reloadThenStart: String(localized: "Then reload \(app) and start osmates in its list of MCP servers.")
        }
    }

    static func done(_ action: AgentAppsModel.Action, app: AgentApp) -> String {
        switch action {
        case .connect: String(localized: "Connected \(app.name). \(nextStep(app.nextStep, app: app.name))")
        case .change: String(localized: "Changed \(app.name). \(nextStep(app.nextStep, app: app.name))")
        case .disconnect: String(localized: "Disconnected \(app.name). \(nextStep(app.nextStep, app: app.name))")
        }
    }
}
