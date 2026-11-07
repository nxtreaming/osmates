import Foundation
import OSMatesDomain
import OSMatesPresentation

// Collect Diagnostics' words. Each part's details are the collector's, which `osmates diagnostics --list` prints too.
public enum DiagnosticsWords {
    public static func title(of part: DiagnosticsPart) -> String {
        switch part {
        case .logs: String(localized: "OSMates’ logs", bundle: .module)
        case .reports: String(localized: "Crash and resource reports", bundle: .module)
        case .panics: String(localized: "Panic and memory reports", bundle: .module)
        case .machines: String(localized: "Machines", bundle: .module)
        case .guest: String(localized: "Guest logs", bundle: .module)
        case .audit: String(localized: "Agent activity", bundle: .module)
        }
    }

    public static func window(_ window: Duration) -> String {
        let hours = Int(window.components.seconds / 3600)
        if hours == 1 { return String(localized: "The last hour", bundle: .module) }
        return hours <= 24
            ? String(localized: "The last \(hours) hours", bundle: .module)
            : String(localized: "The last \(hours / 24) days", bundle: .module)
    }

    public static var asking: String {
        String(localized: "Asking the background service…", bundle: .module)
    }

    // Without the library's listing the machine names are unknown, so hiding cannot take them out.
    public static func personalNote(namesKnown: Bool) -> String {
        namesKnown
            ? String(
                localized:
                    "Your account, Mac and machine names, folders and public addresses are replaced; secrets always are.",
                bundle: .module)
            : String(
                localized:
                    "Your account, Mac names, folders and public addresses are replaced; secrets always are. Machine names couldn’t be read, so they may stay in the archive.",
                bundle: .module)
    }

    // `machine` is the chosen machine's name, which the request names by its identifier.
    public static func step(_ step: DiagnosticsStep, machine: String?) -> String {
        switch step {
        case .askingDaemon: asking
        case .readingLog: String(localized: "Reading OSMates’ logs…", bundle: .module)
        case .readingReports: String(localized: "Reading reports…", bundle: .module)
        case .readingMachines: String(localized: "Reading the machines…", bundle: .module)
        case .readingGuest(let named):
            String(localized: "Reading the guest logs of “\(machine ?? named)”…", bundle: .module)
        case .readingAudit: String(localized: "Reading agent activity…", bundle: .module)
        case .writing: String(localized: "Writing the archive…", bundle: .module)
        }
    }

    public static func explanation(of failure: DiagnosticsModel.Failure) -> Explanation {
        switch failure {
        case .collection(let explanation):
            explanation
        case .saving(let file, let reason):
            Explanation(
                problem: String(localized: "OSMates couldn’t save “\(file)”.", bundle: .module), suggestion: reason)
        }
    }
}
