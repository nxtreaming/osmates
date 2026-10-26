import ArgumentParser

struct StatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show whether osmatesd is running, and the shared networks it owns."
    )

    @OptionGroup var output: OutputOptions

    func run() async throws {
        let status = try await makeService().status()
        if output.json {
            try output.printJSON(status)
            return
        }
        let networks =
            status.sharedNetworks.isEmpty ? "none" : status.sharedNetworks.map(\.name).joined(separator: ", ")
        print("osmatesd \(status.version), pid \(status.processIdentifier), since \(status.startedAt.formatted())")
        print("Shared networks: \(networks)")
    }
}
