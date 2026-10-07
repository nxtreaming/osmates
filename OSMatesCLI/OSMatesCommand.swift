import ArgumentParser
import OSMatesApplication
import OSMatesXPC

/// Entry point of `osmates`, the command-line client of `osmatesd`.
@main
struct OSMatesCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "osmates",
        abstract: "Run and manage OSMates virtual machines.",
        subcommands: [StatusCommand.self, VirtualMachineCommand.self, SnapshotCommand.self, MCPCommand.self]
    )
}

/// The composition root of every command: the service, reached over XPC.
func makeService() -> any VirtualMachineService {
    XPCVirtualMachineService(connection: DaemonConnection())
}
