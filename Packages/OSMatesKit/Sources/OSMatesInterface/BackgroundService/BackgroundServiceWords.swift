import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation

// The background service's states and buttons, worded once for the library, its Agents destinations, Machine
// Settings, Settings > General and the welcome (ADR-0232). No "register" or "osmatesd": the person turns it on and off.
public enum BackgroundServiceWords {
    // What it is for, under Settings > General's section and on the welcome's page.
    public static var purpose: String {
        String(
            localized:
                "Your machines run in OSMates’ background service, so they keep running when you close OSMates’ windows or quit it.",
            bundle: .module)
    }

    public static func title(_ state: BackgroundServiceState) -> String {
        switch state {
        case .running: String(localized: "Background Service Is On", bundle: .module)
        case .off: String(localized: "Background Service Is Off", bundle: .module)
        case .waitingForApproval: String(localized: "Allow OSMates in System Settings", bundle: .module)
        case .didNotStart: String(localized: "Background Service Didn’t Start", bundle: .module)
        case .missingFromApp: String(localized: "OSMates Is Missing a Part", bundle: .module)
        case .notResponding: String(localized: "Background Service Isn’t Responding", bundle: .module)
        }
    }

    // What to do, or macOS's and osmatesd's own words for what went wrong.
    public static func description(_ state: BackgroundServiceState) -> String {
        switch state {
        case .running:
            String(localized: "OSMates runs in the background.", bundle: .module)
        case .off:
            String(
                localized: "OSMates runs machines in its background service. Turn it on to use them.", bundle: .module)
        case .waitingForApproval:
            String(
                localized:
                    "macOS keeps OSMates’ background service off until you allow it. In Login Items & Extensions, turn on OSMates under App Background Activity, then come back to this window.",
                bundle: .module)
        case .didNotStart(let error):
            reason(error)
        case .missingFromApp:
            String(localized: "This copy lacks its background service. Download OSMates again.", bundle: .module)
        case .notResponding(let problem):
            problem.description
        }
    }

    // Settings > General's Status row.
    public static func status(_ state: BackgroundServiceState) -> String {
        switch state {
        case .running: String(localized: "On", bundle: .module)
        case .off: String(localized: "Off", bundle: .module)
        case .waitingForApproval: String(localized: "Waiting for your approval", bundle: .module)
        case .didNotStart: String(localized: "Didn’t start", bundle: .module)
        case .missingFromApp: String(localized: "Missing from this copy", bundle: .module)
        case .notResponding: String(localized: "Not responding", bundle: .module)
        }
    }

    public static func symbolName(_ state: BackgroundServiceState) -> String {
        switch state {
        case .running: "checkmark.circle"
        case .off: "power"
        case .waitingForApproval: "hand.raised"
        case .didNotStart, .missingFromApp, .notResponding: "exclamationmark.triangle"
        }
    }

    public static func title(of action: BackgroundServiceAction) -> String {
        switch action {
        case .turnOn: String(localized: "Turn On", bundle: .module)
        case .openLoginItems: String(localized: "Open Login Items Settings…", bundle: .module)
        case .registerAgain, .reconnect: String(localized: "Try Again", bundle: .module)
        case .openDownloadPage: String(localized: "Open Download Page…", bundle: .module)
        case .collectDiagnostics: String(localized: "Collect Diagnostics…", bundle: .module)
        }
    }

    public static var turnOff: String { String(localized: "Turn Off…", bundle: .module) }
    public static var turnOffQuestion: String {
        String(localized: "Turn off the background service?", bundle: .module)
    }
    public static var turnOffMessage: String {
        String(
            localized: "No machine can start until you turn it on again here. OSMates doesn’t turn it on by itself.",
            bundle: .module)
    }
    public static var turnOffConfirmation: String { String(localized: "Turn Off", bundle: .module) }

    public static func turnOffFailure(_ reason: String) -> String {
        String(localized: "macOS didn’t turn it off: \(reason)", bundle: .module)
    }

    // launchd may still remove the job a Turn Off ended (ADR-0093 point 9); any other reason is macOS's.
    private static func reason(_ error: LaunchAgentError) -> String {
        switch error {
        case .alreadyRegistered:
            String(localized: "macOS was still turning it off. Try again in a moment.", bundle: .module)
        case .failed(let reason):
            reason
        case .requiresApproval, .readOnlyVolume, .missingFromApp:
            error.description
        }
    }
}
