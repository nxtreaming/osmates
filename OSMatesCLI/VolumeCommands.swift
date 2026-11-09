import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain

// Libraries on any APFS volume, and moves between them (ADR-0159). `vm move` is the pointer's.
extension VirtualMachineCommand {
    struct MoveTo: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            commandName: "move-to",
            abstract: "Move a shut-down machine to the library on another volume.",
            discussion: """
                The machine's bundle is copied into the volume's OSMates Machines folder, read back and compared, and \
                only then leaves where it was: a cancelled or failed move leaves the machine where it was and puts the \
                copy in the trash of the volume's library. The volume must be APFS and attached to this Mac. The copy \
                needs the room of every file in the bundle, each snapshot's clone counted again. Name the startup \
                volume to bring a machine back to the library in Application Support. A macOS machine moved to a \
                volume that can leave this Mac says what iCloud in it does if it starts on another Mac. \
                `osmates vm volumes` lists the volumes.
                """)

        @Argument(help: "The machine, shut down.")
        var machine: String

        @Argument(help: "The volume's name, or its UUID from `osmates vm volumes`.")
        var volume: String

        @OptionGroup var output: OutputOptions<MachineMoveResult>

        func run() async throws {
            let service = makeService()
            let interrupt = JobInterrupt(service)
            defer { interrupt.end() }
            let job = try await service.startJob(.moveMachine(MachineMoveRequest(machine: machine, volume: volume)))
            let status = try await follow(job, in: service, quiet: output.json, interrupt: interrupt)
            guard case .moved(let result) = try result(of: status) else { return }
            if output.json {
                try output.printJSON(result)
                return
            }
            print("Moved \(result.machine) from \(result.from) to \(result.to).")
            if let note = result.note {
                print(note)
            }
        }
    }

    struct Volumes: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the volumes machines are on or can go to.",
            discussion: """
                The startup volume holds the library in Application Support; any other APFS volume attached to this \
                Mac holds one in its OSMates Machines folder once a machine is made on it or moved to it. A volume \
                that isn't attached is listed with its machines, which are offline until it is back. A volume no \
                machine can go to says why.
                """)

        @OptionGroup var output: OutputOptions<[MachineVolume]>

        func run() async throws {
            let volumes = try await makeService().library(includingSpace: false).volumes
            if output.json {
                try output.printJSON(volumes)
                return
            }
            for volume in volumes {
                print("\(volume.id)  \(volume.name)  \(Self.summary(of: volume))")
            }
        }

        static func summary(of volume: MachineVolume) -> String {
            let machines = volume.machines == 1 ? "1 machine" : "\(volume.machines) machines"
            var parts = [machines]
            if volume.isStartup {
                parts.append("startup volume")
            } else if volume.canLeaveTheMac {
                parts.append("can leave this Mac")
            }
            if let reason = volume.refusalReason {
                parts.append(reason)
            }
            return parts.joined(separator: ", ")
        }
    }
}
