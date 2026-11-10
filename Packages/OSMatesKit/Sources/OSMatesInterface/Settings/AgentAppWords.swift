import Foundation
import OSMatesDomain
import OSMatesPresentation

enum AgentAppWords {
    static func state(_ state: AgentApp.State) -> String {
        switch state {
        case .notConnected: String(localized: "Not Connected", bundle: .module)
        case .connected(let profile): String(localized: "Connected with \(profile.title) tools", bundle: .module)
        case .connectedToAnother: String(localized: "Connected to Another Copy of OSMates", bundle: .module)
        case .mixed: String(localized: "Connected in Some of Its Settings", bundle: .module)
        case .unreadable: String(localized: "Settings Can’t Be Read", bundle: .module)
        }
    }

    // Under the app's name: its state, each file's when they differ, or why its settings can't be read, which its
    // section's header says.
    static func detail(of app: AgentApp) -> String {
        switch app.state {
        case .mixed:
            app.files.map { String(localized: "\($0.path): \(state($0.state))", bundle: .module) }
                .joined(separator: "\n")
        case .unreadable(let reason):
            reason
        case .notConnected, .connected, .connectedToAnother:
            state(app.state)
        }
    }

    // The row's button, with the app's name for VoiceOver, since every row has one.
    static func connect(_ app: AgentApp) -> String {
        app.isConnected
            ? String(localized: "Change “\(app.name)”…", bundle: .module)
            : String(localized: "Connect “\(app.name)”…", bundle: .module)
    }

    static func nextStep(_ step: AgentApp.NextStep, app: String) -> String {
        switch step {
        case .newSession: String(localized: "Then start a new \(app) session.", bundle: .module)
        case .restart: String(localized: "Then restart \(app).", bundle: .module)
        case .reloadThenStart:
            String(localized: "Then reload \(app) and start osmates in its list of MCP servers.", bundle: .module)
        }
    }

    static func done(_ done: AgentAppsModel.Done) -> String {
        let app = done.app.name
        let next = nextStep(done.app.nextStep, app: app)
        return switch done.action {
        case .connect: String(localized: "Connected \(app). \(next)", bundle: .module)
        case .change: String(localized: "Changed \(app). \(next)", bundle: .module)
        case .disconnect: String(localized: "Disconnected \(app). \(next)", bundle: .module)
        }
    }

    static func title(_ sheet: AgentAppsModel.Sheet) -> String {
        let app = sheet.app.name
        return switch sheet.action {
        case .connect: String(localized: "Connect \(app) to OSMates", bundle: .module)
        case .change: String(localized: "Change \(app)’s Tools", bundle: .module)
        case .disconnect: String(localized: "Disconnect \(app) from OSMates", bundle: .module)
        }
    }
}
