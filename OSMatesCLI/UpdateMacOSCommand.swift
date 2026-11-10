import ArgumentParser
import Foundation
import OSMatesClients
import OSMatesDomain
import OSMatesXPC

extension VirtualMachineCommand {
    struct UpdateMacOS: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            commandName: "update-macos",
            abstract: "Save a running macOS machine, then install the macOS update Software Update offers it.",
            discussion: """
                OSMates lists the updates with softwareupdate in the machine, saves the machine as a snapshot named \
                "Before macOS <version>", and only then has macOS install the update of the machine's own major \
                version, as the machine's account, with the password `vm password` keeps. If the snapshot cannot \
                be taken, nothing is installed. macOS restarts the machine to install, which can \
                take 30 minutes or more; this command follows it and says which version came back. To go back, \
                revert to the snapshot it names. --list only lists. An upgrade to a new major version is named and \
                left to System Settings in the machine. Control-C stops following; once softwareupdate runs, the \
                install goes on in the machine.
                """)

        @Argument(help: "The machine's name or identifier.")
        var machine: String

        @Flag(help: "List what Software Update offers the machine and change nothing.")
        var list = false

        @Option(help: "The label of the update to install, as --list prints it.")
        var update: String?

        @OptionGroup var output: OutputOptions<MacOSUpdateResult>

        func validate() throws {
            if list, update != nil { throw ValidationError("--list installs nothing, so it takes no --update.") }
        }

        func run() async throws {
            let service = makeService()
            let job = try await service.startJob(.updateMacOS(machine: machine, label: update, install: !list))
            let streaming = Task {
                guard !output.json, !list else { return }
                try? await stream(job.id, from: service)
            }
            let status = try await follow(job, in: service, quiet: output.json)
            await streaming.value
            guard case .macOSUpdate(let found) = try result(of: status) else { return }
            if output.json {
                try output.printJSON(found)
                return
            }
            if list {
                for item in found.items {
                    print(Self.line(of: item, result: found))
                }
            }
            if let snapshot = found.snapshot {
                print("Saved as snapshot \"\(snapshot.name)\" (\(snapshot.id.uuidString)) first.")
            }
            print(found.text.description)
        }

        // "macOS 27.2-26B123  27.2  6.2 GB  restarts": the label and title are the guest's words, escaped.
        static func line(of item: SoftwareUpdateItem, result: MacOSUpdateResult) -> String {
            var parts = [GuestText.inlineEscaped(item.label)]
            if let version = item.version { parts.append(version.description) }
            if let size = item.size { parts.append(size.formatted(.byteCount(style: .file))) }
            if item.restarts { parts.append("restarts") }
            if item == result.update { parts.append("installed by update-macos") }
            if item == result.upgrade { parts.append("an upgrade, for System Settings") }
            return parts.joined(separator: "  ")
        }
    }
}
