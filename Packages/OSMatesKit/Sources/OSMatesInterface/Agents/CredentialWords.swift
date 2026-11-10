import Foundation
import OSMatesDomain
import OSMatesPresentation

// Never the value (ADR-0160).
public enum CredentialWords {
    public static func kind(_ place: CredentialEditor.Place) -> String {
        switch place {
        case .header: String(localized: "Header", bundle: .module)
        case .basic: String(localized: "Basic Authentication Password", bundle: .module)
        case .query: String(localized: "Query Parameter", bundle: .module)
        }
    }

    public static func place(_ place: CredentialPlace) -> String {
        switch place {
        case .header(let field, let prefix?):
            String(localized: "\(field) header after “\(prefix)”", bundle: .module)
        case .header(let field, nil):
            String(localized: "\(field) header", bundle: .module)
        case .basic:
            String(localized: "Basic authentication password", bundle: .module)
        case .query(let parameter):
            String(localized: "\(parameter) query parameter", bundle: .module)
        }
    }

    public static func use(_ use: CredentialUse) -> String {
        String(
            localized: "\(use.host.description), \(place(use.place))", bundle: .module,
            comment: "A host and where in a request to it the credential goes")
    }

    public static func hosts(of credential: CredentialSummary) -> String {
        credential.uses.map(\.host.description).joined(separator: ", ")
    }

    public static func variable(_ name: String) -> String {
        String(localized: "Placeholder in \(name)", bundle: .module)
    }

    public static var notGranted: String {
        String(localized: "Not granted to any machine", bundle: .module)
    }

    public static func state(_ state: CredentialsModel.GrantState, machine: String) -> String {
        switch state {
        case .until(let end): String(localized: "Until \(Formats.precise(end))", bundle: .module)
        case .untilStop: String(localized: "Until “\(machine)” stops", bundle: .module)
        case .always: String(localized: "Until revoked", bundle: .module)
        case .expired(let end): String(localized: "Expired \(Formats.precise(end))", bundle: .module)
        case .endedAtStop(let end):
            String(localized: "Ended when “\(machine)” stopped, \(Formats.precise(end))", bundle: .module)
        }
    }

    public static func summary(of row: CredentialsModel.GrantRow) -> String {
        let state = state(row.state, machine: row.grant.machine)
        guard row.grant.includesClones else { return state }
        return String(localized: "\(state), clones keep it", bundle: .module, comment: "A grant's end, then this")
    }

    public static func length(_ length: CredentialGrantEditor.Length) -> String {
        switch length {
        case .hour: String(localized: "1 Hour", bundle: .module)
        case .eightHours: String(localized: "8 Hours", bundle: .module)
        case .day: String(localized: "24 Hours", bundle: .module)
        case .week: String(localized: "7 Days", bundle: .module)
        case .month: String(localized: "30 Days", bundle: .module)
        case .untilStop: String(localized: "Until the Machine Stops", bundle: .module)
        case .always: String(localized: "Until Revoked", bundle: .module)
        }
    }

    // Only the guest's claim (ADR-0160 point 7).
    public static func trust(_ state: GuestTrustState) -> String {
        switch state {
        case .trusted: String(localized: "Trusted", bundle: .module)
        case .awaitingApproval: String(localized: "Waiting for an administrator", bundle: .module)
        case .removed: String(localized: "Removed", bundle: .module)
        case .unavailable(let reason):
            String(
                localized: "Can’t be trusted: \(GuestText.escaped(GuestText.printable(reason)))", bundle: .module,
                comment: "The guest's own reason follows")
        }
    }

    public static func failureTitle(_ failure: CredentialsModel.Failure) -> String {
        let credential = failure.credential ?? ""
        let machine = failure.machine ?? ""
        return switch failure.action {
        case .revoke where !machine.isEmpty:
            String(localized: "“\(credential)” was not revoked on “\(machine)”", bundle: .module)
        case .revoke, .revokeEverywhere:
            String(localized: "“\(credential)” was not revoked", bundle: .module)
        case .remove: String(localized: "“\(credential)” was not removed", bundle: .module)
        case .trust: String(localized: "“\(machine)” was not asked to trust the authority", bundle: .module)
        case .removeTrust:
            String(localized: "The authority was not removed from “\(machine)”", bundle: .module)
        }
    }

    public static func removeQuestion(_ credential: CredentialSummary) -> String {
        String(localized: "Remove “\(credential.name)”?", bundle: .module)
    }

    public static func removeMessage(_ credential: CredentialSummary) -> String {
        let machines = credential.grants.map { "“\($0.machine)”" }
        guard !machines.isEmpty else {
            return String(localized: "Its value is deleted from your Keychain. This can’t be undone.", bundle: .module)
        }
        let list = machines.formatted(.list(type: .and))
        return String(
            localized:
                "It is revoked on \(list) first, then its value is deleted from your Keychain. This can’t be undone.",
            bundle: .module)
    }

    public static func revokeEverywhereQuestion(_ credential: CredentialSummary) -> String {
        String(localized: "Revoke “\(credential.name)” on every machine?", bundle: .module)
    }

    public static var revokeEverywhereMessage: String {
        String(localized: "Requests with its placeholder are refused from now on.", bundle: .module)
    }

    public static func editorTitle(_ editor: CredentialEditor) -> String {
        editor.isNew
            ? String(localized: "Add a Credential", bundle: .module)
            : String(localized: "Change “\(editor.name)”", bundle: .module)
    }

    // The sheets and alerts run only the edition's See Plans and Account Settings….
    static let performed: Set<RecoveryAction.Kind> = [.openPage, .accountSettings]

    static func performable(_ explanation: Explanation) -> Explanation {
        var shown = explanation
        shown.actions = explanation.actions.filter { performed.contains($0.kind) }
        return shown
    }

    public static func noneGranted(to machine: String) -> String {
        String(localized: "No Credential Is Granted to “\(machine)”", bundle: .module)
    }
}
