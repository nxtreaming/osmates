import Foundation
import OSMatesDomain

// Names and addresses come from the account service, which other Macs report to, so they reach the terminal escaped.
public enum AccountText {
    public static func lines(_ overview: AccountOverview, now: Date = .now) -> [String] {
        let status = overview.account
        let entitlement = overview.entitlement
        return [entitlement.standing] + account(status, entitlement, now: now) + edition(entitlement)
            + next(status, entitlement.basis)
    }

    public static func lines(_ macs: [AccountMac], now: Date = .now) -> [String] {
        guard !macs.isEmpty else { return ["The account has no Mac."] }
        return macs.map { mac in
            var facts: [String] = []
            if mac.isThisMac {
                facts.append("This Mac.")
            } else if let seen = mac.lastSeen {
                facts.append("Last seen \(day(seen)).")
            }
            if mac.licensedSince == nil {
                facts.append("Holds none of the account's places.")
            }
            if let until = mac.heldOffline(at: now) {
                facts.append(held(until: until))
            }
            return "\(GuestText.escaped(mac.name))  \(mac.id)"
                + (facts.isEmpty ? "" : "  " + facts.joined(separator: " "))
        }
    }

    // `osmates account --help`.
    public static var help: String {
        let adds = { (edition: Edition) in
            EditionFeature.allCases.filter { $0.edition == edition }.map(\.title).joined(separator: ", ")
        }
        return """
            osmatesd decides the edition at each check. The app from osmates.com with account sign-in follows its \
            account on every version, betas included. A copy without account sign-in, such as a build from source, \
            has no account: it runs everything before 1.0 and OSMates Free from 1.0.

            Only osmatesd signs in and holds the account's tokens. At the Mac's screen, `sign-in` opens the sign-in \
            in OSMates. Over SSH, or with --device, it prints a page and a code to enter in any browser. A Mac \
            without internet imports an activation file made for its machine ID on the TablePro Account.

            OSMates Free runs \(StartWait.count(Entitlement.freeMachineLimit)) at once.
            Pro adds: \(adds(.pro)).
            Team adds to Pro: \(adds(.team)).

            Nothing that runs stops when a license ends: its settings stay, and what needs Pro or Team is refused \
            from then on.
            """
    }

    static func account(_ status: AccountStatus, _ entitlement: Entitlement, now: Date) -> [String] {
        var lines: [String] = []
        switch status.availability {
        case .notInThisBuild:
            break
        case .signedOut:
            let activated = status.activatedUntil(entitlement, at: now)
            lines.append("Not signed in." + (activated.map { " " + held(until: $0) } ?? ""))
            if let machineID = status.machineID {
                lines.append("Machine ID: \(GuestText.escaped(machineID))")
            }
        case .signedIn:
            let address = status.email.map { " as \(GuestText.escaped($0))" } ?? ""
            lines.append("Signed in\(address)\(seats(status.teams)).")
            var thisMac =
                status.thisMac.map { "This Mac: \(GuestText.escaped($0.name))." }
                ?? "This Mac holds none of the account's places."
            if let inUse = status.macsInUse, let limit = status.macLimit {
                thisMac += " \(inUse) of \(limit) Macs in use."
            }
            if let until = status.thisMac?.heldOffline(at: now) {
                thisMac += " " + held(until: until)
            }
            lines.append(thisMac)
            lines.append("Last confirmed: " + (status.lastConfirmed.map(day) ?? "not yet"))
        }
        if let problem = status.problem(besides: entitlement) {
            lines.append(
                Self.problem(problem, holdsUntil: entitlement.edition == .free ? nil : entitlement.validThrough))
        }
        return lines
    }

    static func edition(_ entitlement: Entitlement) -> [String] {
        var lines = ["Machines at once: " + (entitlement.machineLimit.map(String.init) ?? "any number")]
        for edition in [Edition.pro, .team] {
            let features = entitlement.features.filter { $0.edition == edition }.map(\.title)
            lines.append(
                "\(edition.title) features: " + (features.isEmpty ? "none" : features.joined(separator: ", ")))
        }
        if let updatesThrough = entitlement.updatesThrough {
            lines.append("Pro on releases through: \(day(updatesThrough))")
        }
        for late in entitlement.lateRenewals {
            lines.append("Free on releases between: \(day(late.ended)) and \(day(late.renewed)) (renewed late)")
        }
        if let validThrough = entitlement.validThrough {
            lines.append("Account confirmed through: \(day(validThrough))")
        }
        return lines
    }

    // As a failure's steps read: `To <purpose>: <command>`.
    static func next(_ status: AccountStatus, _ basis: EditionBasis) -> [String] {
        switch status.availability {
        case .notInThisBuild:
            return [howToGetAnAccount(basis)]
        case .signedOut:
            return [
                "To sign in: osmates account sign-in",
                "To use an activation file made for this machine ID on \(page(status)): osmates account import <file>",
            ]
        case .signedIn:
            return ["To list the account's Macs: osmates account macs"]
                + (status.manageURL.map { ["To manage your TablePro Account: \(GuestText.escaped($0.absoluteString))"] }
                    ?? [])
                + ["To sign out: osmates account sign-out"]
        }
    }

    static func howToGetAnAccount(_ basis: EditionBasis) -> String {
        switch basis {
        case .builtFromSource:
            "A build from source has no account. OSMates Pro and Team come with the app from osmates.com."
        case .beta:
            "This copy has no account sign-in, and needs none before 1.0."
        case .account:
            "OSMates Pro and Team come with a TablePro Account, which the app from osmates.com signs in to."
        }
    }

    // The host comes from the private package's endpoints, through the status.
    static func page(_ status: AccountStatus) -> String {
        status.manageHost.map { "your TablePro Account at \(GuestText.escaped($0))" } ?? "your TablePro Account"
    }

    // The status's problem, with how long the account's last word holds.
    static func problem(_ problem: AccountProblem, holdsUntil: Date?) -> String {
        switch problem {
        case .unreachable(let since):
            "OSMates hasn't reached the account service since \(day(since))."
                + (holdsUntil.map { " This Mac keeps its plan until \(day($0))." } ?? "")
        case .keychainUnavailable:
            "The login keychain is locked, or won't give OSMates this Mac's sign-in without asking, so the account "
                + "can't be checked. Log in at this Mac once, or use an activation file."
        case .revokeFailed:
            "OSMates couldn't tell the account service about the sign-out. This Mac forgot the sign-in anyway, and "
                + "the service's copy runs out by itself."
        }
    }

    static func seats(_ teams: [String]) -> String {
        let names = teams.map(GuestText.escaped)
        guard let last = names.last else { return "" }
        let listed = names.count == 1 ? last : names.dropLast().joined(separator: ", ") + " and " + last
        return names.count == 1 ? ", with a seat in \(listed)" : ", with seats in \(listed)"
    }

    static func held(until date: Date) -> String {
        "Activated without internet until \(day(date))."
    }

    static func day(_ date: Date) -> String {
        date.formatted(.iso8601.year().month().day())
    }
}
