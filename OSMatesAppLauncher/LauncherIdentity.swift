import Foundation
import OSMatesSeamlessHost
import OSMatesSeamlessWire

// What osmatesd wrote into this launcher's Info.plist, and how it was opened.
struct LauncherIdentity {
    // The name the person sees in the menu bar and the Dock.
    var name: String
    var machine: String
    var app: String
    var build: String
    var team: String?
    var opening: LauncherOpening

    init(bundle: Bundle, arguments: [String]) {
        func value(_ key: String) -> String {
            (bundle.object(forInfoDictionaryKey: key) as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        }
        let named = [value("CFBundleDisplayName"), value("CFBundleName")].first { !$0.isEmpty }
        name = named ?? "OSMates App"
        machine = value(WireKeys.machineInfoKey)
        app = value(WireKeys.appInfoKey)
        build = value(WireKeys.buildInfoKey)
        let team = value(WireKeys.teamInfoKey)
        self.team = team.isEmpty || team.hasPrefix("$(") ? nil : team
        opening = LauncherOpening(arguments: arguments)
    }

    var opened: Bool {
        opening == .byThePerson
    }

    // Nil for the template, which names no machine or app.
    var request: LauncherRequest? {
        guard !machine.isEmpty, !app.isEmpty else { return nil }
        return .connect(machine: machine, app: app, build: build, opened: opened)
    }
}
