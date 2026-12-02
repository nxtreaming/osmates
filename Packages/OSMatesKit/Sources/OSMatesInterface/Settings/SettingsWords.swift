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
}
