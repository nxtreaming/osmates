import Foundation
import OSMatesDomain

// What the security key's sheet says, and the reason the Touch ID or password panel gives (ADR-0199). The site and
// account names are the guest's.
public enum SecurityKeyWords {
    public static func title(_ purpose: SecurityKeyQuestion.Purpose) -> String {
        switch purpose {
        case .register(let site, _):
            String(
                localized: "Create a passkey for “\(site)”?", bundle: .module,
                comment: "The site, as the guest names it")
        case .signIn(let site, _):
            String(localized: "Sign in to “\(site)”?", bundle: .module, comment: "The site, as the guest names it")
        case .alreadyRegistered(let site):
            String(
                localized: "“\(site)” already has a passkey on this security key", bundle: .module,
                comment: "The site, as the guest names it")
        case .manage: String(localized: "Manage the passkeys on the security key?", bundle: .module)
        case .select: String(localized: "Use this security key?", bundle: .module)
        case .erase: String(localized: "Erase the security key?", bundle: .module)
        }
    }

    public static func message(_ question: SecurityKeyQuestion) -> String {
        let machine = question.machine
        switch question.purpose {
        case .register(_, let account?):
            return String(
                localized: "“\(machine)” asks its security key for a passkey for the account “\(account)”.",
                bundle: .module, comment: "The machine, and the account as the guest names it")
        case .register(_, nil):
            return String(localized: "“\(machine)” asks its security key for a passkey.", bundle: .module)
        case .signIn(_, let accounts) where accounts.count > 1:
            return String(
                localized: "“\(machine)” asks its security key to sign in. Choose the account.", bundle: .module)
        case .signIn(_, let accounts):
            if let account = accounts.first, !account.isEmpty {
                return String(
                    localized: "“\(machine)” asks its security key to sign in as “\(account)”.", bundle: .module,
                    comment: "The machine, and the account as the guest names it")
            }
            return String(localized: "“\(machine)” asks its security key to sign in.", bundle: .module)
        case .alreadyRegistered:
            return String(
                localized: "The security key of “\(machine)” makes no second passkey for this site.", bundle: .module)
        case .manage:
            return String(
                localized: "“\(machine)” asks to list, change or delete the passkeys on its security key.",
                bundle: .module)
        case .select:
            return String(localized: "“\(machine)” asks whether you mean its security key.", bundle: .module)
        case .erase:
            return String(
                localized:
                    "“\(machine)” asks to erase its security key. Sites can’t sign in with its passkeys after that.",
                bundle: .module)
        }
    }

    public static let confirms = String(localized: "Touch ID or your Mac’s password confirms it.", bundle: .module)

    public static func action(_ purpose: SecurityKeyQuestion.Purpose) -> String {
        switch purpose {
        case .register: String(localized: "Create Passkey", bundle: .module)
        case .signIn: String(localized: "Sign In", bundle: .module)
        case .alreadyRegistered: String(localized: "OK", bundle: .module)
        case .manage, .select: String(localized: "Continue", bundle: .module)
        case .erase: String(localized: "Erase", bundle: .module)
        }
    }

    public static func account(_ name: String) -> String {
        name.isEmpty ? String(localized: "Unnamed account", bundle: .module) : name
    }

    // The Touch ID or password panel's reason, which follows “OSMates is trying to”.
    public static func reason(_ question: SecurityKeyQuestion) -> String {
        let machine = question.machine
        switch question.purpose {
        case .register(let site, _):
            return String(
                localized: "create a passkey for \(site) on the security key of “\(machine)”", bundle: .module,
                comment: "Follows “OSMates is trying to”; the site, then the machine")
        case .signIn(let site, _):
            return String(
                localized: "sign in to \(site) with the security key of “\(machine)”", bundle: .module,
                comment: "Follows “OSMates is trying to”; the site, then the machine")
        case .erase:
            return String(
                localized: "erase the security key of “\(machine)”", bundle: .module,
                comment: "Follows “OSMates is trying to”")
        case .alreadyRegistered, .manage, .select:
            return String(
                localized: "use the security key of “\(machine)”", bundle: .module,
                comment: "Follows “OSMates is trying to”")
        }
    }
}
