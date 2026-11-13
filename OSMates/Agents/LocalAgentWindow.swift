import Foundation
import OSMatesACP
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesInterface
import OSMatesPlatform
import OSMatesPresentation
import SwiftUI

// The person's own agent over ACP: Window > Agent for any machine, and Ask Your Agent for one machine (ADR-0200).
// Its process is a child of the app and ends with the window.
struct LocalAgentWindow: View {
    static let libraryID = "local-agent"
    static let machineID = "local-agent-machine"

    let machine: VirtualMachineID?
    @Environment(LibraryModel.self) private var library
    @State private var model: LocalAgentModel?

    var body: some View {
        Group {
            if let model {
                LocalAgentView(model: model)
            } else {
                ProgressView(String(localized: "Reading the library…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: name, initial: true) {
            guard model == nil, machine == nil || name != nil else { return }
            model = LocalAgentModel(
                machine: machine.flatMap { id in name.map { LocalAgentModel.Machine(id: id, name: $0) } },
                dependencies: Self.dependencies)
        }
        .onDisappear {
            let model = model
            Task { await model?.end() }
        }
    }

    private var name: String? {
        machine.flatMap { id in library.items.first { $0.id == id }?.name }
    }

    // The app's own `osmates mcp`, with the profile the person picks, and no environment of OSMates'.
    static let dependencies: LocalAgentModel.Dependencies = {
        let osmates = Bundle.main.bundleURL.appending(path: "Contents/Helpers/osmates").resolvingSymlinksInPath()
            .path(percentEncoded: false)
        let children = ChildLocalAgents()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        return LocalAgentModel.Dependencies(
            agents: ACPLocalAgents(launcher: children, clientVersion: version), finder: children,
            server: { profile in
                let command = ServerCommand.osmates(path: osmates, profile: profile)
                return LocalAgentServer(name: command.name, command: command.path, arguments: command.arguments)
            },
            preference: LocalAgentPreference(suite: nil))
    }()
}
