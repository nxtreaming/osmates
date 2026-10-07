import ArgumentParser
import Foundation
import OSMatesMCP

/// `osmates mcp`: the OSMates tools for AI agents, over MCP on standard input and output. Register it with an agent,
/// for example `claude mcp add osmates -- <path to osmates> mcp`.
struct MCPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Serve the OSMates tools to an AI agent over MCP on standard input and output."
    )

    func run() async throws {
        let service = makeService()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        try await StdioTransport.serve { send in
            MCPServer(
                toolbox: VirtualMachineToolbox(service: service),
                name: "osmates",
                version: version,
                instructions: VirtualMachineToolbox.instructions,
                send: send
            )
        }
    }
}
