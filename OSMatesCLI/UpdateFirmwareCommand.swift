import ArgumentParser
import Foundation
import OSMatesClients
import OSMatesDomain
import OSMatesXPC

extension VirtualMachineCommand {
    struct UpdateFirmware: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            commandName: "update-firmware",
            abstract: "Save a stopped Windows machine, then update its firmware to Debian's newest EDK2.",
            discussion: """
                OSMates gets the EDK2 a new machine gets, Debian trixie's newest, or the newest one it has offline. \
                When the machine has that build already, nothing changes. Otherwise OSMates saves the machine as a \
                snapshot named "Before firmware <version>", starts Windows without a window and has the guest agent \
                suspend BitLocker for one start, shuts Windows down, replaces the firmware, starts Windows again to \
                resume BitLocker, and shuts it down: about 5 minutes. Until BitLocker resumes, the drive's key is \
                unprotected on its disk. The machine must be shut down first. If the agent does not answer or \
                BitLocker waits for a PIN, nothing changes. --without-agent replaces the firmware without starting \
                Windows: BitLocker asks for its recovery key at the next start unless you suspended it in Windows \
                first. To go back, revert to the snapshot it names.
                """)

        @Argument(help: "The machine's name or identifier.")
        var machine: String

        @Flag(help: "Replace the firmware without asking Windows to suspend BitLocker.")
        var withoutAgent = false

        @OptionGroup var output: OutputOptions<FirmwareUpdateResult>

        func run() async throws {
            let service = makeService()
            let job = try await service.startJob(.updateFirmware(machine: machine, withoutAgent: withoutAgent))
            guard
                case .firmwareUpdate(let update) = try result(
                    of: try await follow(job, in: service, quiet: output.json))
            else { return }
            if output.json {
                try output.printJSON(update)
                return
            }
            print(update.text.description)
        }
    }
}
