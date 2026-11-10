import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation

enum SettingsWords {
    // The home folder as ~, as Finder's Go to Folder takes it.
    static func folder(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    static func absence(_ absence: ImageCacheAbsence, of cache: ImageCacheStatus) -> String {
        switch absence {
        case .notAttached:
            String(
                localized:
                    "“\(cache.volume)” isn’t attached. Images download to your startup disk until you attach it.",
                bundle: .module)
        case .missing:
            String(
                localized:
                    "“\(folder(cache.folder))” is gone. Images download to your startup disk until you choose a folder again.",
                bundle: .module)
        }
    }

    static func service(_ status: LaunchAgentStatus) -> String {
        switch status {
        case .enabled: String(localized: "Running", bundle: .module)
        case .requiresApproval: String(localized: "Waiting for approval in Login Items", bundle: .module)
        case .notRegistered: String(localized: "Not registered", bundle: .module)
        }
    }

    static func networks(_ networks: [NetworkSpec]) -> String {
        networks.isEmpty
            ? String(localized: "None", bundle: .module)
            : networks.map(\.listed).formatted(.list(type: .and))
    }

    static func quit(_ choice: QuitChoice) -> String {
        switch choice {
        case .ask: String(localized: "Ask", bundle: .module)
        case .suspend: String(localized: "Suspend", bundle: .module)
        case .shutDown: String(localized: "Shut Down", bundle: .module)
        }
    }

    static func report(_ subject: ReportsModel.Row.Subject) -> String {
        switch subject {
        case .crash(let process):
            return String(localized: "Crash in \(processName(process))", bundle: .module)
        case .hang(let process, let milliseconds):
            let seconds = (Double(milliseconds) / 1000).formatted(.number.precision(.fractionLength(1)))
            return process == .worker
                ? String(localized: "A machine’s window stopped responding for \(seconds) seconds", bundle: .module)
                : String(localized: "OSMates stopped responding for \(seconds) seconds", bundle: .module)
        case .usage(let day):
            var style = Date.FormatStyle.dateTime.day().month(.wide).year()
            style.timeZone = .gmt
            return String(localized: "Usage for \(day.formatted(style))", bundle: .module)
        case .unreadable:
            return String(localized: "Report", bundle: .module)
        }
    }

    static func processName(_ process: ReportProcess) -> String {
        switch process {
        case .app: "OSMates"
        case .daemon: "osmatesd"
        case .cli: "osmates"
        case .worker: "OSMatesWorker"
        case .virtualization: String(localized: "a machine’s Virtualization service", bundle: .module)
        }
    }

    static func beta(_ failure: BetaLinkFailure) -> String? {
        switch failure {
        case .accessDenied:
            String(
                localized: "This Discord account isn’t a beta tester, or hasn’t accepted the server’s rules yet.",
                bundle: .module)
        case .temporarilyUnavailable:
            String(localized: "osmates.com can’t reach Discord right now. Try again later.", bundle: .module)
        case .expired:
            String(localized: "The sign-in took too long. Try again.", bundle: .module)
        case .slowDown:
            String(localized: "Too many tries. Wait a minute, then try again.", bundle: .module)
        case .stateMismatch, .unexpectedAnswer, .refused:
            String(localized: "osmates.com’s answer doesn’t match this sign-in. Try again.", bundle: .module)
        case .unreachable:
            String(
                localized: "Can’t reach osmates.com. Check your internet connection, then try again.", bundle: .module)
        case .browser(let reason):
            String(localized: "The browser couldn’t sign in: \(reason)", bundle: .module)
        case .keychain(let reason):
            String(localized: "The keychain refused the connection: \(reason)", bundle: .module)
        case .cancelled:
            nil
        }
    }

    // What a membership's access asks of the person, nil while it gets beta updates.
    static func access(_ status: BetaModel.Status) -> String? {
        switch status {
        case .connected(let membership):
            switch membership.access {
            case .active: nil
            case .rules:
                String(
                    localized: "Accept the Discord server’s rules to get beta updates.", bundle: .module)
            case .ended: String(localized: "Your beta access ended.", bundle: .module)
            case .unavailable: String(localized: "Can’t check your beta access right now.", bundle: .module)
            }
        case .ended: String(localized: "Your beta access ended.", bundle: .module)
        case .unchecked: String(localized: "Can’t check your beta access right now.", bundle: .module)
        case .checking, .notConnected: nil
        }
    }
}
