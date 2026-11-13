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
