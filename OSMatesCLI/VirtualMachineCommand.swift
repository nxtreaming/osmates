import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain

struct VirtualMachineCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "vm",
        abstract: """
            Create, start, list, stop and delete virtual machines, see and control them, and run programs and copy \
            files in their guests.
            """,
        subcommands: [
            Create.self, Start.self, List.self, Stop.self, Delete.self, Images.self,
            Screenshot.self, TypeText.self, Key.self, Move.self, Click.self, Drag.self, Scroll.self,
            Exec.self, Copy.self,
        ]
    )

    struct Start: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Start a machine by name, or from a spec file.")

        @Argument(
            help: "A machine's name or identifier, or the path of a VirtualMachineSpec JSON file.",
            completion: .file(extensions: ["json"]))
        var machine: String

        @Option(help: "Seconds to wait for the machine to leave the starting state; 0 returns at once.")
        var wait: Int = 30

        func run() async throws {
            let service = makeService()
            let started: VirtualMachineStatus
            if machine.hasSuffix(".json") {
                let spec = try JSONDecoder().decode(
                    VirtualMachineSpec.self, from: Data(contentsOf: URL(filePath: machine)))
                started = try await service.start(spec)
            } else {
                started = try await service.startMachine(named: machine)
            }
            print("Starting \(started.name) (\(started.id)).")
            guard wait > 0 else { return }

            let deadline = ContinuousClock.now + .seconds(wait)
            while ContinuousClock.now < deadline {
                let status = try await service.virtualMachines().first { $0.id == started.id }
                if let status, status.state != .starting {
                    print("\(status.name) is \(status.state.rawValue)\(status.detail.map { ": \($0)" } ?? "").")
                    if status.state != .running { throw ExitCode.failure }
                    return
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            throw ValidationError("\(started.name) did not leave the starting state within \(wait) seconds.")
        }
    }

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List virtual machines.")

        @OptionGroup var output: OutputOptions

        func run() async throws {
            let statuses = try await makeService().virtualMachines()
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
            let service = makeService()
            let match = try await runningMachine(machine, in: service)
            try await service.stop(match.id)
            print("Asked \(match.name) to shut down.")
        }
    }
}

func runningMachine(_ text: String, in service: any VirtualMachineService) async throws -> VirtualMachineStatus {
    let match = try await service.virtualMachines().first { status in
        !status.state.isFinal
            && (status.id.description.caseInsensitiveCompare(text) == .orderedSame || status.name == text)
    }
    guard let match else { throw ValidationError("No running virtual machine matches \"\(text)\".") }
    return match
}
