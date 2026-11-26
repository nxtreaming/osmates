import Foundation
import OSMatesDomain

// What `osmates account` prints of the edition osmatesd decided (ADR-0164); no sign-in is here yet, so the last line
// says how a build gets an account.
public enum AccountText {
    public static func lines(_ entitlement: Entitlement) -> [String] {
        let day = { (date: Date) in date.formatted(.iso8601.year().month().day()) }
        var lines = [entitlement.standing]
        lines.append("Machines at once: " + (entitlement.machineLimit.map(String.init) ?? "any number"))
        for edition in [Edition.pro, .team] {
            let features = entitlement.features.filter { $0.edition == edition }.map(\.title)
            lines.append(
                "\(edition.title) features: " + (features.isEmpty ? "none" : features.joined(separator: ", ")))
        }
        if let updatesThrough = entitlement.updatesThrough {
            lines.append("Pro on releases through: \(day(updatesThrough))")
        }
        if let validThrough = entitlement.validThrough {
            lines.append("Account confirmed through: \(day(validThrough))")
        }
        lines.append(howToGetAnAccount(entitlement.basis))
        return lines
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

            OSMates Free runs \(StartWait.count(Entitlement.freeMachineLimit)) at once.
            Pro adds: \(adds(.pro)).
            Team adds to Pro: \(adds(.team)).

            Nothing that runs stops when a license ends: its settings stay, and what needs Pro or Team is refused \
            from then on.
            """
    }

    static func howToGetAnAccount(_ basis: EditionBasis) -> String {
        switch basis {
        case .builtFromSource:
            "A build from source has no account. OSMates Pro and Team come with the app from osmates.com."
        case .beta:
            "This copy has no account sign-in, and needs none before 1.0."
        case .account:
            "OSMates Pro and Team come with an OSMates account, which the app from osmates.com signs in to."
        }
    }
}
