import ArgumentParser
import Foundation
import OSMatesDomain

struct VirtualMachineCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "vm",
        abstract: "Start, list and stop virtual machines.",
        subcommands: [Start.self, List.self, Stop.self]
    )

    struct Start: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Start a virtual machine from a spec file.")

        @Argument(help: "Path to a VirtualMachineSpec JSON file.", completion: .file(extensions: ["json"]))
        var spec: String

        @Option(help: "Seconds to wait for the machine to leave the starting state; 0 returns at once.")
        var wait: Int = 30

        func run() async throws {
            let decoded = try JSONDecoder().decode(VirtualMachineSpec.self, from: Data(contentsOf: URL(filePath: spec)))
            let service = try connectService()
            _ = try await service.start(decoded)
            print("Starting \(decoded.name) (\(decoded.id)).")
            guard wait > 0 else { return }

            let deadline = ContinuousClock.now + .seconds(wait)
            while ContinuousClock.now < deadline {
                let status = try await service.virtualMachines().first { $0.id == decoded.id }
                if let status, status.state != .starting {
                    print("\(status.name) is \(status.state.rawValue)\(status.detail.map { ": \($0)" } ?? "").")
                    if status.state != .running { throw ExitCode.failure }
                    return
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            throw ValidationError("\(decoded.name) did not leave the starting state within \(wait) seconds.")
        }
    }

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List virtual machines.")

        @OptionGroup var output: OutputOptions

        func run() async throws {
            let statuses = try await connectService().virtualMachines()
            if output.json {
                try output.printJSON(statuses)
                return
            }
            for status in statuses {
                let state = status.state.rawValue.padding(toLength: 8, withPad: " ", startingAt: 0)
                print("\(status.id)  \(state)  \(status.name)")
            }
        }
    }

    struct Stop: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Shut a virtual machine down.")

        @Argument(help: "The machine's identifier or name.")
        var machine: String

        func run() async throws {
            let service = try connectService()
            let statuses = try await service.virtualMachines()
            let match = statuses.first { status in
                status.id.description.caseInsensitiveCompare(machine) == .orderedSame || status.name == machine
            }
            guard let match, !match.state.isFinal else {
                throw ValidationError("No running virtual machine matches \"\(machine)\".")
            }
            try await service.stop(match.id)
            print("Asked \(match.name) to shut down.")
        }
    }
}
