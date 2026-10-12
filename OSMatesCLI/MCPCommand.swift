import ArgumentParser
import Darwin
import Foundation
import OSMatesMCP
import OSMatesVision
import OSMatesXPC

struct MCPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Serve the OSMates tools to AI agents over MCP, and register them with the agents.",
        subcommands: [Serve.self, Install.self, Uninstall.self, Clients.self],
        defaultSubcommand: Serve.self
    )

    struct Serve: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Serve the OSMates tools to an AI agent over MCP on standard input and output."
        )

        @Option(help: "The tools the agent may list and call: read-only, operator or full.", transform: toolProfile)
        var profile = ToolProfile.full

        func run() async throws {
            let service = makeService()
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
            let toolbox = VirtualMachineToolbox(
                service: service, jobs: service, recognizer: VisionTextRecognizer(), profile: profile,
                session: getpid(),
                openFile: { path in try HandedFiles.open(URL(filePath: (path as NSString).expandingTildeInPath)) })
            try await StdioTransport.serve { send in
                MCPServer(
                    toolbox: toolbox, name: "osmates", version: version,
                    instructions: VirtualMachineToolbox.instructions, send: send)
            }
        }
    }
}

func toolProfile(_ text: String) throws -> ToolProfile {
    guard let profile = ToolProfile(rawValue: text) else {
        throw ValidationError("\"\(text)\" is not a profile; use read-only, operator or full.")
    }
    return profile
}
