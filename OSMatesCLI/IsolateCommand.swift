import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP

extension VirtualMachineCommand {
    // The person's switch; agents can't isolate a machine or turn anything back on (ADR-0243).
    struct Isolate: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Cut what a machine reaches past its disks, and say what it still reaches.",
            discussion: """
                Turns off the machine's shared folders, clipboard, drag and drop, USB devices and port forwards, and \
                blocks its network, or with --keep-allowlist keeps the allowed destinations it has. Each part goes \
                at once, also while the machine runs; one that can't go now is named with why, and one that needs a \
                restart says so. Credentials stay granted, and agents keep their permissions. Turn each part back on \
                yourself with `osmates vm set`, `osmates vm egress` and `osmates vm usb`.

                Examples:
                $ osmates vm isolate dev
                $ osmates vm isolate dev --keep-allowlist
                """)

        @Argument(help: MachineArgument.help)
        var machine: String

        @Flag(help: "Keep the machine's allowed destinations rather than blocking its network.")
        var keepAllowlist = false

        @OptionGroup var output: OutputOptions<IsolationReport>

        func run() async throws {
            let report = try await makeService().isolate(machine, network: keepAllowlist ? .keepAllowlist : .blocked)
            if output.json {
                try output.printJSON(report)
                return
            }
            for line in Self.describe(report) {
                print(line)
            }
        }

        static func describe(_ report: IsolationReport) -> [String] {
            var lines: [String] = []
            if !report.cut.isEmpty {
                lines.append("Turned off for \(report.machine): \(words(report.cut)).")
            } else if report.failed.isEmpty, report.restartNeeded.isEmpty {
                lines.append("\(report.machine) had nothing left to turn off.")
            }
            if !report.restartNeeded.isEmpty {
                lines.append(
                    "Off once OSMates restarts \(report.machine), with `osmates vm restart "
                        + "\(ShellWords.machine(report.machine))`: \(words(report.restartNeeded)).")
            }
            for failure in report.failed {
                lines.append("Not turned off: \(words([failure.part])): \(failure.reason)")
            }
            return lines + VirtualMachineToolbox.describe(report.reach, of: report.machine)
        }

        static func words(_ parts: [IsolationPart]) -> String {
            parts.map { part in
                switch part {
                case .shares: "shared folders"
                case .clipboard: "the clipboard"
                case .dragAndDrop: "drag and drop"
                case .usbDevices: "USB devices"
                case .forwards: "port forwards"
                case .network: "the network"
                }
            }
            .joined(separator: ", ")
        }
    }
}
