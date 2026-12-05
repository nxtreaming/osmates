import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesXPC

// A name and a host name a command gives, checked before it runs, so a wrong one exits 64 (ADR-0235).
enum MachineNameArguments {
    static func check(name: String?, hostName: String?) throws {
        if let name, let problem = MachineName.problem(of: MachineName.normalized(name)) {
            throw ValidationError(MachineConfigurationError.invalidName(name, problem).description)
        }
        if let hostName, !HostName.isValid(hostName) {
            throw ValidationError(MachineConfigurationError.invalidHostName(hostName).description)
        }
    }

    // "Build Server (build-server)", with the host name only when it differs from the name.
    static func named(_ machine: some ConfiguredMachine) -> String {
        machine.hostName == machine.name ? machine.name : "\(machine.name) (\(machine.hostName))"
    }
}

extension VirtualMachineCommand {
    struct Rename: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Give a machine a new name, or a new host name while it's shut down.",
            discussion: """
                The name is what OSMates shows: up to 64 characters, without a slash or a colon. The host name is \
                the machine's name in ssh and, for Linux, the guest's own, which it takes at its next start. \
                Windows, macOS and FreeBSD keep their own computer names.

                Examples:
                $ osmates vm rename dev "Build Server"
                $ osmates vm rename "Build Server" --host-name build
                """)

        @Argument(help: MachineArgument.help)
        var machine: String

        @Argument(help: "The new name.")
        var name: String?

        @Option(
            name: .customLong("host-name"),
            help: ArgumentHelp(
                "The new host name: lowercase letters, digits and hyphens.", valueName: "host-name"))
        var hostName: String?

        @OptionGroup var output: OutputOptions<MachineInfo>

        func validate() throws {
            guard name != nil || hostName != nil else {
                throw ValidationError("Give a new name, --host-name, or both.")
            }
            try MachineNameArguments.check(name: name, hostName: hostName)
        }

        func run() async throws {
            let service = makeService()
            let before = try await service.info(of: machine)
            let info = try await service.change(
                .rename(name: name, hostName: hostName), of: before.status.id.description)
            if output.json {
                try output.printJSON(info)
                return
            }
            if info.status.name != before.status.name {
                print("Renamed \"\(before.status.name)\" to \"\(info.status.name)\".")
            }
            if let configuration = info.configuration, configuration.hostName != before.configuration?.hostName {
                let guest = configuration.operatingSystem == .linux ? ", and the guest takes it at its next start" : ""
                print(
                    "\"\(info.status.name)\" has the host name \(configuration.hostName): ssh "
                        + "\(configuration.hostName) reaches it\(guest).")
            }
        }
    }
}
