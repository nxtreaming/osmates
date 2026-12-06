import AppKit
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesPresentation

// The same registrar as `osmates mcp install`, with this app's own osmates (ADR-0107 point 2).
enum AgentAppsFactory {
    static func setup(osmates: URL, canRegister: Bool) -> AgentAppsSetup {
        let (home, searchFolders) = locations()
        let path = osmates.resolvingSymlinksInPath().path(percentEncoded: false)
        let registrar = ClientRegistrar(
            home: home, environment: ProcessInfo.processInfo.environment, searchFolders: searchFolders)
        return AgentAppsSetup(
            apps: { apps(registrar, osmates: path) },
            plan: { id, profile in try plan(registrar, id: id, profile: profile, osmates: path) },
            terminalCommand: { id, profile in
                registrar.client(withID: id)?.installCommand(osmates: path, profile: profile) ?? ""
            },
            canRegister: canRegister)
    }

    // The person's home, or in a Debug build the UI tests' own, where alone `claude` is looked for.
    private static func locations() -> (home: URL, searchFolders: [URL]?) {
        #if DEBUG
            if let test = TestClientHome.folder {
                return (test, [test.appending(path: ".local/bin")])
            }
        #endif
        return (FileManager.default.homeDirectoryForCurrentUser, nil)
    }

    // A client whose files can't be read may or may not be on this Mac.
    nonisolated private static func apps(_ registrar: ClientRegistrar, osmates: String) -> [AgentApp] {
        registrar.clients.map { client in
            let installed: AgentApp.Installed
            let files: [AgentApp.File]
            do {
                let status = try registrar.status(of: client)
                installed = status.isInstalled ? .yes : .no
                files = client.configurationFiles.map { file in
                    let entry = status.registrations.first { $0.file == file }.map { registration in
                        AgentApp.Entry(program: registration.command?.path, profile: registration.command?.profile)
                    }
                    return AgentApp.File(
                        url: file, path: registrar.display(file), state: AgentApp.state(of: entry, osmates: osmates))
                }
            } catch {
                installed = .unknown
                let reason = Explanation(error).description
                files = client.configurationFiles.map { file in
                    AgentApp.File(url: file, path: registrar.display(file), state: .unreadable(reason))
                }
            }
            return AgentApp(
                id: client.id, name: client.name, installed: installed, files: files, locatedBy: client.locatedBy,
                nextStep: nextStep(client.nextStep),
                application: client.applications.lazy.compactMap(NSWorkspace.shared.urlForApplication).first)
        }
    }

    nonisolated private static func plan(
        _ registrar: ClientRegistrar, id: String, profile: AgentProfile?, osmates: String
    ) throws -> AgentAppPlan {
        guard let client = registrar.client(withID: id) else { return AgentAppPlan() }
        let plan: ClientPlan
        do {
            plan =
                try profile.map { try registrar.plan(installing: .osmates(path: osmates, profile: $0), in: client) }
                ?? registrar.plan(uninstallingFrom: client)
        } catch ClientError.commandNotFound(let name) {
            return AgentAppPlan(missing: name)
        }
        return AgentAppPlan(
            changes: plan.changes.map { change in
                AgentAppPlan.Change(
                    file: registrar.display(change.file), lines: change.lines.map(line),
                    backup: change.backup.map(registrar.display))
            },
            removedFolders: plan.removedDirectories.map(registrar.display),
            commands: plan.commands.map { [$0.executable.path(percentEncoded: false)] + $0.arguments },
            apply: {
                do {
                    try await registrar.apply(plan)
                } catch ClientError.changedSincePlan {
                    throw AgentAppsSetup.ChangedSincePlan()
                }
            })
    }

    nonisolated private static func line(_ line: ConfigurationChange.Line) -> AgentAppPlan.Line {
        switch line.kind {
        case .unchanged: AgentAppPlan.Line(.unchanged, line.text)
        case .removed: AgentAppPlan.Line(.removed, line.text)
        case .added: AgentAppPlan.Line(.added, line.text)
        }
    }

    nonisolated private static func nextStep(_ step: MCPClient.NextStep) -> AgentApp.NextStep {
        switch step {
        case .newSession: .newSession
        case .restart: .restart
        case .reloadThenStart: .reloadThenStart
        }
    }
}
