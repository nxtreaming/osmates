import Foundation

// What the two report switches send, worded once for the welcome and Settings > Privacy, so the two never say it
// differently (ADR-0126, ADR-0232).
public enum ReportWords {
    public static var crashReports: String { String(localized: SettingsItem.crashReports.title) }
    public static var crashReportsDetail: String {
        String(localized: "When an OSMates program crashes or the app stops responding.", bundle: .module)
    }

    public static var usageStatistics: String { String(localized: SettingsItem.usageStatistics.title) }
    public static var usageStatisticsDetail: String {
        String(
            localized: "Once a day: versions, the Mac’s model and memory, and counts of machines, starts and crashes.",
            bundle: .module)
    }

    public static var optIn: String {
        String(localized: "OSMates sends reports only if you turn them on.", bundle: .module)
    }

    public static var contents: String {
        String(
            localized:
                "Reports never name your machines, files or accounts, hold nothing from inside your machines, and carry no identifier.",
            bundle: .module)
    }

    public static var turningOffDeletes: String {
        String(localized: "Turning a switch off deletes what wasn’t sent.", bundle: .module)
    }

    // A beta build that can send reports asks its testers (ADR-0216).
    public static var betaRequest: String {
        String(
            localized: "Beta testers: please send crash reports, so every crash you run into can be fixed.",
            bundle: .module)
    }

    public static var unavailable: String { String(localized: "This build doesn’t send reports.", bundle: .module) }
    public static var managedOff: String {
        String(localized: "Your organization turned reports off for this Mac.", bundle: .module)
    }

    // Settings > Privacy's footer.
    public static var privacyFooter: String { "\(contents) \(turningOffDeletes)" }
}
