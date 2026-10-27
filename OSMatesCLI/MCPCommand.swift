import ArgumentParser
import Darwin
import Foundation
import OSMatesDomain
import OSMatesMCP
import OSMatesVision
import OSMatesXPC
import Synchronization

struct MCPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Serve the OSMates tools to AI agents over MCP, and register them with the agents.",
        subcommands: [Serve.self, Install.self, Uninstall.self, Clients.self],
        defaultSubcommand: Serve.self
    )

    struct Serve: AsyncParsableCommand {
        // Named, so that --experimental-dump-help gives it as the default subcommand.
        static let configuration = CommandConfiguration(
            commandName: "serve",
            abstract: "Serve the OSMates tools to an AI agent over MCP on standard input and output."
        )

        @Option(help: "The tools the agent may list and call: read-only, operator or full.")
        var profile = ProfileArgument(.full)

        // Every session to osmatesd opens as this process's agent session, which osmatesd holds to the profile and
        // to what the person allowed the program that started it (ADR-0077 point 1).
        func run() async throws {
            let process = getpid()
            let reported = ReportedName()
            let profile = profile.profile
            let connection = DaemonConnection.agentSession {
                AgentSessionHello(processIdentifier: process, profile: profile, reportedName: reported.name)
            }
            let service = XPCVirtualMachineService(connection: connection)
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
            let toolbox = VirtualMachineToolbox(
                service: service, jobs: service, access: service, recognizer: VisionTextRecognizer(), profile: profile,
                session: getpid(),
                openFile: { path in try HandedFiles.open(URL(filePath: (path as NSString).expandingTildeInPath)) })
            try await StdioTransport.serve { send in
                MCPServer(
                    toolbox: toolbox, name: "osmates", version: version,
                    instructions: VirtualMachineToolbox.instructions, clientName: { reported.name = $0 }, send: send)
            }
        }
    }
}

// The name the client gave in MCP, shown to the person only as what it reports.
private final class ReportedName: Sendable {
    private let value = Mutex<String?>(nil)

    var name: String? {
        get { value.withLock { $0 } }
        set { value.withLock { $0 = newValue } }
    }
}

struct ProfileArgument: ExpressibleByArgument {
    var profile: AgentProfile

    init(_ profile: AgentProfile) {
        self.profile = profile
    }

    init?(argument: String) {
        guard let profile = AgentProfile(rawValue: argument) else { return nil }
        self.profile = profile
    }

    static var allValueStrings: [String] { AgentProfile.allCases.map(\.rawValue) }

    var defaultValueDescription: String { profile.rawValue }
}
