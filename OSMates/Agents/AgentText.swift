import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation

// What the app says of agents' clients and questions, in its own localized words; the domain's wording is the command
// line's, MCP's and errors'. Paths the model named show their control and bidi characters escaped (ADR-0077 point 7).
enum AgentText {
    static func name(_ client: AgentClient) -> String {
        switch client.kind {
        case .unidentified: String(localized: "an unidentified program")
        case .guest: client.name
        case .adHoc, .unsigned: String(localized: "“\(client.name)” (unverified)")
        case .team, .apple:
            client.organization.map { String(localized: "“\(client.name)” by \($0)") }
                ?? String(localized: "“\(client.name)”")
        case .remote: String(localized: "token “\(client.name)”")
        }
    }

    // A question's line beside the signature (ADR-0143 point 9).
    static func claim(_ claim: ClientClaim) -> String {
        switch claim {
        case .reported(let name): String(localized: "Reports itself as \(GuestText.quoted(name)).")
        case .commands: String(localized: "Uses the osmates agent commands.")
        }
    }

    // Why a duration is missing.
    static func limit(_ kind: AgentClient.Kind) -> String? {
        switch kind {
        case .team, .apple, .guest, .remote: nil
        case .adHoc, .unsigned:
            String(localized: "Its signature does not name who made it, so it can be allowed for 24 hours at most.")
        case .unidentified:
            String(localized: "OSMates could not tell which program it is, so it can be allowed for this session only.")
        }
    }

    // `account` is the machine's administrator account, which input and programs act as.
    static func scope(_ scope: AgentScope, administrator account: String?) -> String {
        switch scope {
        case .observe: String(localized: "See its screen, state and logs")
        case .input:
            account.map { String(localized: "Type and click as “\($0)”, an administrator") }
                ?? String(localized: "Type and click")
        case .execUser: String(localized: "Run programs as an account that is not an administrator")
        case .execAdmin:
            account.map { String(localized: "Run programs as an administrator, “\($0)” or the system") }
                ?? String(localized: "Run programs as an administrator or the system")
        case .guestFiles: String(localized: "Read and write its files")
        case .hostTransfer: String(localized: "Copy files between it and this Mac")
        case .snapshots: String(localized: "Take and revert snapshots")
        case .lifecycle: String(localized: "Start, stop, clone and delete it, and grow its disk")
        case .network: String(localized: "Forward this Mac's ports to it, and change its network")
        }
    }

    static func duration(_ duration: GrantDuration) -> String {
        switch duration {
        case .session: String(localized: "For This Session")
        case .day: String(localized: "For 24 Hours")
        case .always: String(localized: "Always")
        }
    }

    // What a question asks, for the notification and the questions that wait.
    static func summary(_ subject: ApprovalSubject) -> String {
        switch subject {
        case .grant(let question):
            question.machineName.map { String(localized: "Use “\($0)”") } ?? String(localized: "Create machines")
        case .copy(let copy) where copy.direction == .toGuest:
            String(localized: "Copy \(macPath(copy.hostPath)) from this Mac to “\(copy.machineName)”")
        case .copy(let copy):
            String(
                localized: "Copy \(guestPath(copy.guestPath)) from “\(copy.machineName)” to \(macPath(copy.hostPath))")
        case .hostFile(let path, _):
            String(localized: "Read \(macPath(path)) on this Mac")
        case .deleteMachine(_, let name, _):
            String(localized: "Delete “\(name)”")
        case .useAgain(_, let name):
            String(localized: "Use “\(name)” again")
        case .forward(let question):
            String(localized: "Forward this Mac's ports to “\(question.machineName)”")
        }
    }

    // "localhost:8080 on this Mac to localhost:80 in the guest", one line a forward.
    static func forward(_ forward: PortForward) -> String {
        let port = forward.transport == .udp ? "\(forward.hostPort) (UDP)" : "\(forward.hostPort)"
        return String(
            localized: "localhost:\(port) on this Mac to \(forward.guest.endpoint(forward.guestPort)) in the guest")
    }

    static func macPath(_ path: String) -> String {
        GuestText.escaped((path as NSString).abbreviatingWithTildeInPath)
    }

    static func guestPath(_ path: String) -> String {
        GuestText.escaped(path)
    }

    // MARK: - The Agents window (ADR-0107)

    static func section(_ section: AgentsSection) -> String {
        switch section {
        case .apps: String(localized: "Apps")
        case .permissions: String(localized: "Permissions")
        case .activity: String(localized: "Activity")
        case .recordings: String(localized: "Recordings")
        }
    }

    static func symbol(_ section: AgentsSection) -> String {
        switch section {
        case .apps: "puzzlepiece.extension"
        case .permissions: "person.badge.key"
        case .activity: "list.bullet.rectangle"
        case .recordings: "record.circle"
        }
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

    static func target(_ target: PermissionTarget, names: [VirtualMachineID: String]) -> String {
        switch target {
        case .machine(let id): names[id].map { "“\($0)”" } ?? id.description
        case .newMachines: String(localized: "New Machines")
        }
    }

    // What a client's grants on one target give, and until when.
    static func row(_ row: PermissionsModel.TargetRow) -> String {
        guard !row.scopes.isEmpty else { return String(localized: "Nothing allowed") }
        let scopes = row.scopes.sorted().map { shortScope($0) }.formatted(.list(type: .and))
        if row.asksAgain {
            return String(localized: "\(scopes); asks again first")
        }
        switch row.duration {
        case .always: return String(localized: "\(scopes), always")
        case .session: return String(localized: "\(scopes), for its session")
        case .day:
            let until = row.until?.formatted(date: .abbreviated, time: .shortened) ?? ""
            return String(localized: "\(scopes), until \(until)")
        }
    }

    static func shortScope(_ scope: AgentScope) -> String {
        switch scope {
        case .observe: String(localized: "see")
        case .input: String(localized: "type and click")
        case .execUser: String(localized: "run programs")
        case .execAdmin: String(localized: "run programs as an administrator")
        case .guestFiles: String(localized: "read and write files")
        case .hostTransfer: String(localized: "copy with this Mac")
        case .snapshots: String(localized: "snapshots")
        case .lifecycle: String(localized: "start, stop, clone and delete")
        case .network: String(localized: "forward ports")
        }
    }

    static func creator(_ access: CreatorAccess, names: [VirtualMachineID: String]) -> String {
        let scopes =
            access.scopes.isEmpty
            ? String(localized: "nothing") : access.scopes.sorted().map { shortScope($0) }.formatted(.list(type: .and))
        if let origin = access.origin {
            let name = names[origin].map { "“\($0)”" } ?? origin.description
            return String(localized: "Cloned it from \(name): may \(scopes), what it may do there")
        }
        return String(localized: "Made this machine: may \(scopes) while it may create machines")
    }

    static func kind(_ kind: AgentClient.Kind) -> String {
        switch kind {
        case .team: String(localized: "Signed by its developer")
        case .apple: String(localized: "Signed by Apple")
        case .adHoc: String(localized: "Signed without a developer’s certificate")
        case .unsigned: String(localized: "Not signed")
        case .unidentified: String(localized: "Not identified")
        case .guest: String(localized: "Programs in the machine")
        case .remote: String(localized: "A client over HTTP with a token you made")
        }
    }
}
