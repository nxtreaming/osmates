import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation

// What the app says of agents, their permissions and their questions, in its own localized words; the domain's wording
// is the command line's, MCP's and errors'. Paths the model named show their control and bidi characters escaped
// (ADR-0077 point 7).
public enum AgentWords {
    public static func name(_ client: AgentClient) -> String {
        switch client.kind {
        case .unidentified: String(localized: "an unidentified program", bundle: .module)
        case .guest: client.name
        case .adHoc, .unsigned: String(localized: "“\(client.name)” (unverified)", bundle: .module)
        case .team, .apple:
            client.organization.map { String(localized: "“\(client.name)” by \($0)", bundle: .module) }
                ?? String(localized: "“\(client.name)”", bundle: .module)
        case .remote: String(localized: "token “\(client.name)”", bundle: .module)
        }
    }

    // The name in a menu item or a sentence that names the agent again.
    public static func shortName(_ client: AgentClient) -> String {
        switch client.kind {
        case .unidentified: String(localized: "an unidentified program", bundle: .module)
        case .guest: client.name
        case .team, .apple, .adHoc, .unsigned: "“\(client.name)”"
        case .remote: String(localized: "token “\(client.name)”", bundle: .module)
        }
    }

    // A question's line beside the signature (ADR-0143 point 9).
    public static func claim(_ claim: ClientClaim) -> String {
        switch claim {
        case .reported(let name):
            String(localized: "Reports itself as \(GuestText.quoted(name)).", bundle: .module)
        case .commands: String(localized: "Uses OSMates’ command line.", bundle: .module)
        }
    }

    public static func signedBy(_ signer: String) -> String {
        String(localized: "Signed by \(signer)", bundle: .module)
    }

    // Why a duration is missing.
    public static func limit(_ kind: AgentClient.Kind) -> String? {
        switch kind {
        case .team, .apple, .guest, .remote: nil
        case .adHoc, .unsigned:
            String(
                localized: "Its signature does not name who made it, so it can be allowed for 24 hours at most.",
                bundle: .module)
        case .unidentified:
            String(
                localized: "OSMates could not tell which program it is, so it can be allowed for this session only.",
                bundle: .module)
        }
    }

    // `account` is the machine's administrator account, which input and programs act as.
    public static func scope(_ scope: AgentScope, administrator account: String?) -> String {
        switch scope {
        case .observe: String(localized: "See its screen, state and logs", bundle: .module)
        case .input:
            account.map { String(localized: "Type and click as “\($0)”, an administrator", bundle: .module) }
                ?? String(localized: "Type and click", bundle: .module)
        case .execUser: String(localized: "Run programs as an account that is not an administrator", bundle: .module)
        case .execAdmin:
            account.map {
                String(localized: "Run programs as an administrator, “\($0)” or the system", bundle: .module)
            }
                ?? String(localized: "Run programs as an administrator or the system", bundle: .module)
        case .guestFiles: String(localized: "Read and write its files", bundle: .module)
        case .hostTransfer: String(localized: "Copy files between it and this Mac", bundle: .module)
        case .snapshots: String(localized: "Take and revert snapshots", bundle: .module)
        case .lifecycle: String(localized: "Start, stop, clone and delete it, and grow its disk", bundle: .module)
        case .network: String(localized: "Forward this Mac's ports to it, and change its network", bundle: .module)
        case .usb: String(localized: "Attach and detach this Mac's USB devices", bundle: .module)
        }
    }

    public static func duration(_ duration: GrantDuration) -> String {
        switch duration {
        case .session: String(localized: "For This Session", bundle: .module)
        case .day: String(localized: "For 24 Hours", bundle: .module)
        case .always: String(localized: "Always", bundle: .module)
        }
    }

    // What a question asks, for the notification and the questions that wait.
    public static func summary(_ subject: ApprovalSubject) -> String {
        switch subject {
        case .grant(let question):
            question.machineName.map { String(localized: "Use “\($0)”", bundle: .module) }
                ?? String(localized: "Create machines", bundle: .module)
        case .copy(let copy) where copy.direction == .toGuest:
            String(localized: "Copy \(macPath(copy.hostPath)) from this Mac to “\(copy.machineName)”", bundle: .module)
        case .copy(let copy):
            String(
                localized: "Copy \(guestPath(copy.guestPath)) from “\(copy.machineName)” to \(macPath(copy.hostPath))",
                bundle: .module)
        case .hostFile(let path, _):
            String(localized: "Read \(macPath(path)) on this Mac", bundle: .module)
        case .deleteMachine(_, let name, _):
            String(localized: "Delete “\(name)”", bundle: .module)
        case .useAgain(_, let name):
            String(localized: "Use “\(name)” again", bundle: .module)
        case .forward(let question):
            String(localized: "Forward this Mac's ports to “\(question.machineName)”", bundle: .module)
        }
    }

    // The Agent Question window's title, which VoiceOver reads and the Window menu lists.
    public static func question(_ subject: ApprovalSubject, client: AgentClient) -> String {
        let client = name(client)
        return switch subject {
        case .grant(let grant):
            grant.machineName.map { String(localized: "Allow \(client) to use “\($0)”?", bundle: .module) }
                ?? String(localized: "Allow \(client) to create machines?", bundle: .module)
        case .copy(let copy) where copy.direction == .toGuest:
            String(localized: "Allow \(client) to copy a file from this Mac to “\(copy.machineName)”?", bundle: .module)
        case .copy(let copy):
            String(localized: "Allow \(client) to copy a file from “\(copy.machineName)” to this Mac?", bundle: .module)
        case .hostFile:
            String(localized: "Allow \(client) to read a file on this Mac?", bundle: .module)
        case .deleteMachine(_, let name, _):
            String(localized: "Allow \(client) to delete “\(name)”?", bundle: .module)
        case .useAgain(_, let name):
            String(localized: "Allow \(client) to use “\(name)” again?", bundle: .module)
        case .forward(let question):
            String(
                localized: "Allow \(client) to forward this Mac's ports to “\(question.machineName)”?", bundle: .module)
        }
    }

    public static var noQuestionsWaiting: String {
        String(localized: "No Questions Waiting", bundle: .module)
    }

    // A waiting question's Answer…, as VoiceOver names it, since every question has one.
    public static func answer(_ subject: ApprovalSubject, client: AgentClient) -> String {
        String(localized: "Answer \(shortName(client)): \(summary(subject))…", bundle: .module)
    }

    public static func onMac(_ name: String) -> String {
        String(localized: "On “\(name)”", bundle: .module)
    }

    public static func moreWaiting(_ count: Int) -> String {
        String(localized: "\(count) more waiting", bundle: .module)
    }

    // "localhost:8080 on this Mac to localhost:80 in the guest", one line a forward.
    public static func forward(_ forward: PortForward) -> String {
        let port = forward.transport == .udp ? "\(forward.hostPort) (UDP)" : "\(forward.hostPort)"
        return String(
            localized: "localhost:\(port) on this Mac to \(forward.guest.endpoint(forward.guestPort)) in the guest",
            bundle: .module)
    }

    public static func macPath(_ path: String) -> String {
        GuestText.escaped((path as NSString).abbreviatingWithTildeInPath)
    }

    public static func guestPath(_ path: String) -> String {
        GuestText.escaped(path)
    }

    public static func target(_ target: PermissionTarget, names: [VirtualMachineID: String]) -> String {
        switch target {
        case .machine(let id): names[id].map { "“\($0)”" } ?? id.description
        case .newMachines: String(localized: "New Machines", bundle: .module)
        }
    }

    // A target's Allow…, as VoiceOver names it, since every target with no grant has one.
    public static func allow(
        _ client: AgentClient, on target: PermissionTarget, names: [VirtualMachineID: String]
    ) -> String {
        String(localized: "Allow \(shortName(client)) on \(self.target(target, names: names))…", bundle: .module)
    }

    // A row's scopes, briefly: "See the screen, type and click, and run programs".
    public static func scopes(_ scopes: Set<AgentScope>, on target: PermissionTarget) -> String {
        guard !scopes.isEmpty else { return String(localized: "Nothing allowed", bundle: .module) }
        if target == .newMachines {
            return String(localized: "Create, clone and run throwaway machines", bundle: .module)
        }
        let listed = scopes.sorted().map(shortScope).formatted(.list(type: .and))
        return listed.prefix(1).uppercased() + listed.dropFirst()
    }

    public static func shortScope(_ scope: AgentScope) -> String {
        switch scope {
        case .observe: String(localized: "see the screen", bundle: .module)
        case .input: String(localized: "type and click", bundle: .module)
        case .execUser: String(localized: "run programs", bundle: .module)
        case .execAdmin: String(localized: "run programs as an administrator", bundle: .module)
        case .guestFiles: String(localized: "read and write files", bundle: .module)
        case .hostTransfer: String(localized: "copy files with this Mac", bundle: .module)
        case .snapshots: String(localized: "take and revert snapshots", bundle: .module)
        case .lifecycle: String(localized: "manage its lifecycle", bundle: .module)
        case .network: String(localized: "forward ports", bundle: .module)
        case .usb: String(localized: "attach USB devices", bundle: .module)
        }
    }

    // Until when a row's grants last: the earliest end of a 24 Hours grant, and "Partly" when its scopes last
    // differently, two 24 Hours grants included.
    public static func lasting(_ row: PermissionsModel.TargetRow) -> String {
        if row.asksAgain { return String(localized: "Asks again first", bundle: .module) }
        let ends = row.lasting.values.compactMap { lasting -> Date? in
            if case .until(let end) = lasting { end } else { nil }
        }
        if row.isMixed {
            if let end = ends.min() {
                return String(localized: "Partly until \(Formats.precise(end))", bundle: .module)
            }
            return String(localized: "Partly for its session", bundle: .module)
        }
        switch row.lasting.values.first?.duration ?? row.duration {
        case .always: return String(localized: "Always", bundle: .module)
        case .session: return String(localized: "For its session", bundle: .module)
        case .day:
            guard let end = ends.min() ?? row.until else { return String(localized: "For 24 hours", bundle: .module) }
            return String(localized: "Until \(Formats.precise(end))", bundle: .module)
        }
    }

    // One scope's own time, under its toggle in the editor.
    public static func lasting(_ lasting: PermissionsModel.Lasting) -> String {
        switch lasting {
        case .session: String(localized: "For its session", bundle: .module)
        case .until(let end): String(localized: "Until \(Formats.precise(end))", bundle: .module)
        case .always: String(localized: "Always", bundle: .module)
        }
    }

    public static func limited(by profile: AgentProfile) -> String {
        String(localized: "Limited by \(profile.title)", bundle: .module)
    }

    // A grant row in one line, for a machine's Settings.
    public static func row(_ row: PermissionsModel.TargetRow) -> String {
        let parts = [scopes(row.scopes, on: row.target), lasting(row)] + (row.limit.map { [limited(by: $0)] } ?? [])
        return parts.map { $0 + "." }.joined(separator: " ")
    }

    // What making a machine gives its creator: on a clone, what it may do with the origin.
    public static func creator(_ access: CreatorAccess, by agent: AgentClient? = nil, names: [VirtualMachineID: String])
        -> String
    {
        let machine = target(.machine(access.machine), names: names)
        let may =
            if let origin = access.origin, names[origin] == nil {
                String(
                    localized: "It may do nothing with \(machine), as the machine it was cloned from is gone.",
                    bundle: .module)
            } else if let origin = access.origin {
                String(
                    localized:
                        "It may do with \(machine) what it may do with \(target(.machine(origin), names: names)).",
                    bundle: .module)
            } else if access.scopes.isEmpty {
                String(
                    localized: "It may do nothing with \(machine) while it may not create machines.", bundle: .module)
            } else {
                String(
                    localized:
                        "It may \(access.scopes.sorted().map(shortScope).formatted(.list(type: .and))) with \(machine) while it may create machines.",
                    bundle: .module)
            }
        guard let agent else { return may }
        return String(localized: "Made by \(shortName(agent)).", bundle: .module) + " " + may
    }

    // The link of a creator row, to the row its access comes from.
    public static func showSource(of access: CreatorAccess, names: [VirtualMachineID: String]) -> String {
        guard let origin = access.origin else {
            return String(localized: "Show New Machines Permissions", bundle: .module)
        }
        return String(localized: "Show Permissions of \(target(.machine(origin), names: names))", bundle: .module)
    }

    public static func kind(_ kind: AgentClient.Kind) -> String {
        switch kind {
        case .team: String(localized: "Signed by its developer", bundle: .module)
        case .apple: String(localized: "Signed by Apple", bundle: .module)
        case .adHoc: String(localized: "Signed without a developer’s certificate", bundle: .module)
        case .unsigned: String(localized: "Not signed", bundle: .module)
        case .unidentified: String(localized: "Not identified", bundle: .module)
        case .guest: String(localized: "Programs in the machine", bundle: .module)
        case .remote: String(localized: "A client over HTTP with a token you made", bundle: .module)
        }
    }

    public static func allowOnAnotherMachine() -> String {
        String(localized: "Allow on Another Machine…", bundle: .module)
    }

    public static func revokeEverything(for client: AgentClient) -> String {
        String(localized: "Revoke Everything for \(shortName(client))…", bundle: .module)
    }

    public static func revokeEverythingQuestion(_ client: AgentClient) -> String {
        String(localized: "Revoke everything \(shortName(client)) may do?", bundle: .module)
    }

    public static var revokeEverythingMessage: String {
        String(
            localized: "It may do nothing on any machine until you allow it again. A session that runs asks first.",
            bundle: .module)
    }

    public static func failureTitle(_ action: PermissionsModel.Failure.Action) -> String {
        switch action {
        case .save: String(localized: "What the agent may do did not change", bundle: .module)
        case .revoke: String(localized: "The permission was not revoked", bundle: .module)
        case .profile: String(localized: "The Access Limit did not change", bundle: .module)
        }
    }

    public static func editorProblem(_ problem: GrantEditor.Problem, client: AgentClient?, target: String)
        -> Explanation
    {
        switch problem {
        case .changedElsewhere:
            Explanation(
                problem: String(
                    localized: "What \(client.map(shortName) ?? "") may do on \(target) changed while you edited it.",
                    bundle: .module),
                suggestion: String(
                    localized:
                        "The sheet now shows what it may do there, with your changes on it. Check them, then save again.",
                    bundle: .module),
                kind: .temporary)
        case .refused(let explanation):
            explanation
        }
    }
}
