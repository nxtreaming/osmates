import Foundation
import OSMatesDomain

// Settings > Account's line for the report to the team the organization names (ADR-0239 points 4 and 17).
enum TeamReportWords {
    // The account service names the team; until it does, the team is the organization's.
    static func title(_ view: TeamMacReportView) -> String {
        guard let name = view.standing?.teamName else {
            return String(localized: "Reports to your organization’s team", bundle: .module)
        }
        if view.standing?.status == .removed {
            return String(localized: "Removed from \(name)", bundle: .module)
        }
        return String(localized: "Reports to \(name)", bundle: .module)
    }

    static func detail(_ view: TeamMacReportView, signedIn: Bool) -> String {
        guard signedIn else {
            return String(
                localized: "Your organization asks this Mac to report to its team after you sign in.", bundle: .module)
        }
        guard let state = view.standing else {
            return String(
                localized:
                    "Your organization asks this Mac to report to its team. OSMates asks the team at the next check.",
                bundle: .module)
        }
        switch state.status {
        case .waiting:
            return String(localized: "Waiting for your team’s approval.", bundle: .module)
        case .active:
            guard let last = state.lastReport else { return String(localized: "No report yet.", bundle: .module) }
            return String(localized: "Last report \(EditionWords.day(last)).", bundle: .module)
        case .removed:
            return String(
                localized: "The team removed this Mac. It asks again after you next sign in.", bundle: .module)
        case .refused:
            return refusal(state.refusal ?? .service, team: state.teamName)
        }
    }

    // A refusal the person or the team can do something about shows as a problem.
    static func isProblem(_ view: TeamMacReportView) -> Bool {
        guard let state = view.standing, state.status == .refused else { return false }
        return state.refusal == .seat || state.refusal == .plan
    }

    static func refusal(_ refusal: TeamMacReportState.Refusal, team: String?) -> String {
        switch refusal {
        case .service:
            return String(localized: "The account service doesn’t take reports from Macs yet.", bundle: .module)
        case .team:
            guard let team else {
                return String(localized: "Your team doesn’t take reports from its Macs.", bundle: .module)
            }
            return String(localized: "\(team) doesn’t take reports from its Macs.", bundle: .module)
        case .seat:
            return String(
                localized:
                    "Your account holds no seat in the team your organization names, so this Mac doesn’t report to it.",
                bundle: .module)
        case .plan:
            guard let team else {
                return String(localized: "Your team’s plan doesn’t include its Macs.", bundle: .module)
            }
            return String(localized: "The plan of \(team) doesn’t include its Macs.", bundle: .module)
        }
    }

    // What goes, and what never does, as the notice the request names says it.
    static func notice(_ view: TeamMacReportView) -> String {
        guard let team = view.standing?.teamName else {
            return String(
                localized:
                    "Your team receives one report a day from this Mac: the app, the Mac, the managed keys in force, how the last daily audit export went, the number of temporary machines and each other machine’s system, version, source and settings. A report never holds a machine’s name, a path or what a guest wrote.",
                bundle: .module)
        }
        return String(
            localized:
                "\(team) receives one report a day from this Mac: the app, the Mac, the managed keys in force, how the last daily audit export went, the number of temporary machines and each other machine’s system, version, source and settings. A report never holds a machine’s name, a path or what a guest wrote.",
            bundle: .module)
    }

    static func reportTitle(_ view: TeamMacReportView) -> String {
        guard let team = view.standing?.teamName else {
            return String(localized: "Report to Your Team", bundle: .module)
        }
        return String(localized: "Report to \(team)", bundle: .module)
    }

    static func reportKind(_ view: TeamMacReportView) -> String {
        switch view.kind {
        case .sent?:
            guard let last = view.standing?.lastReport else {
                return String(localized: "The last report the team took, exactly as it went.", bundle: .module)
            }
            return String(
                localized: "The last report the team took, exactly as it went on \(EditionWords.day(last)).",
                bundle: .module)
        case .pending?:
            return String(localized: "Not sent yet. This is exactly what goes.", bundle: .module)
        case .preview?, nil:
            return String(localized: "What a report holds now. Nothing was sent.", bundle: .module)
        }
    }
}
