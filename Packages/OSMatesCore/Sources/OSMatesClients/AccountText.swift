import Foundation
import OSMatesDomain

// Names and addresses come from the account service, which other Macs report to, so they reach the terminal escaped.
public enum AccountText {
    public static func lines(_ overview: AccountOverview, now: Date = .now) -> [String] {
        let status = overview.account
        let entitlement = overview.entitlement
        return [entitlement.standing] + account(status, entitlement, now: now) + team(overview.team, status)
            + edition(entitlement) + next(status, entitlement.basis) + teamNext(overview.team, status)
    }

    // `osmates account report`: what it shows, then the report exactly as it goes.
    public static func report(_ view: TeamMacReportView) throws -> [String] {
        guard let report = view.report else { return [] }
        let team = teamName(view.state)
        let heading =
            switch view.kind {
            case .sent?:
                "This Mac's last report to \(team)"
                    + (view.state?.lastReport.map { ", sent \(day($0))" } ?? "") + ":"
            case .pending?: "This Mac's report to \(team), not sent yet:"
            case .preview?, nil: "What a report to \(team) holds now; nothing was sent:"
            }
        return [heading, String(decoding: try report.encoded(), as: UTF8.self)]
    }

    // The line of the report to the team the organization names (ADR-0239 point 4).
    static func team(_ view: TeamMacReportView?, _ status: AccountStatus) -> [String] {
        guard let view, view.team != nil, status.availability != .notInThisBuild else { return [] }
        guard status.availability == .signedIn else {
            return ["Your organization asks this Mac to report to its team after you sign in."]
        }
        guard let state = view.standing else {
            return ["Your organization asks this Mac to report to its team at the next check."]
        }
        let team = teamName(state)
        switch state.status {
        case .waiting:
            return ["Reports to \(team): waiting for your team's approval."]
        case .active:
            return ["Reports to \(team). Last report: " + (state.lastReport.map(day) ?? "not yet")]
        case .removed:
            return [
                "\(teamName(state, starting: true)) removed this Mac from its Macs. It asks again after the next sign-in."
            ]
        case .refused:
            switch state.refusal {
            case .service?, nil: return ["The account service doesn't take reports from Macs yet."]
            case .team?: return ["\(teamName(state, starting: true)) doesn't take reports from its Macs."]
            case .seat?: return ["Your account holds no seat in the team your organization names."]
            case .plan?: return ["The plan of \(team) doesn't include its Macs."]
            }
        }
    }

    static func teamNext(_ view: TeamMacReportView?, _ status: AccountStatus) -> [String] {
        guard view?.team != nil, status.availability != .notInThisBuild else { return [] }
        return ["To see the report this Mac sends its team: osmates account report"]
    }

    // The service names the team, so it reaches the terminal escaped.
    static func teamName(_ state: TeamMacReportState?, starting: Bool = false) -> String {
        state?.teamName.map(GuestText.escaped) ?? (starting ? "Your team" : "your team")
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
            osmatesd decides the edition at each check. The app from osmates.com follows its account, betas \
            included. A build from source runs everything before 1.0, and OSMates Free from 1.0.

            Over SSH, `sign-in` prints a code to enter in any browser. A Mac without internet imports an \
            activation file.

            OSMates Free is for any use. Every edition runs any number of machines at once, up to two of them macOS.
            Pro adds: \(adds(.pro)).
            Team adds to Pro: \(adds(.team)).

            When a license ends, nothing that runs stops, and what needs Pro or Team is refused from then on.

            Sign-in, Macs and activation: https://osmates.com/docs/account

            Examples:
            $ osmates account
            $ osmates account sign-in --device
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
        var lines: [String] = []
        for edition in [Edition.pro, .team] {
            let features = EditionFeature.allCases.filter { $0.edition == edition && entitlement.features.contains($0) }
                .map(\.title)
            lines.append(
                "\(edition.title) features: " + (features.isEmpty ? "none" : features.joined(separator: ", ")))
        }
        if let updatesThrough = entitlement.updatesThrough {
            lines.append("Pro on releases through: \(day(updatesThrough))")
        } else if let release = entitlement.updatesFromName {
            lines.append("Pro updates: a year from OSMates \(GuestText.escaped(release))")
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
