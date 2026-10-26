import Foundation
import OSMatesDomain

// What the app says of agents' clients and questions, in its own localized words; the domain's wording is the command
// line's, MCP's and errors'. Paths the model named show their control and bidi characters escaped (ADR-0077 point 7).
enum AgentText {
    static func name(_ client: AgentClient) -> String {
        switch client.kind {
        case .unidentified: String(localized: "an unidentified program")
        case .adHoc, .unsigned: String(localized: "“\(client.name)” (unverified)")
        case .team, .apple:
            client.organization.map { String(localized: "“\(client.name)” by \($0)") }
                ?? String(localized: "“\(client.name)”")
        }
    }

    static func reported(_ client: AgentClient) -> String? {
        client.reportedName.map { String(localized: "Reports itself as \(GuestText.quoted($0)).") }
    }

    // Why a duration is missing.
    static func limit(_ kind: AgentClient.Kind) -> String? {
        switch kind {
        case .team, .apple: nil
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
}
