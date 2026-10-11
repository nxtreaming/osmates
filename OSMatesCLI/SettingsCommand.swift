import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP

// How a machine's clipboard meets the Mac's pasteboard, as an option takes it.
struct SharingArgument: ExpressibleByArgument {
    var sharing: ClipboardSharing

    init?(argument: String) {
        guard let sharing = ClipboardSharing(rawValue: argument) else { return nil }
        self.sharing = sharing
    }

    static var allValueStrings: [String] { ClipboardSharing.allCases.map(\.rawValue) }
}

extension VirtualMachineCommand {
    struct Settings: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "set",
            abstract: "Change a machine's settings, at once when it runs.",
            discussion: """
                --clipboard says how a Windows machine's clipboard meets the Mac's pasteboard: off, to-guest (the \\
                Mac's content on Edit > Paste in the machine's window), to-mac (what changes in the guest while its \\
                window is in front) or both. A machine from a spec file changes while it runs only.
                """)

        @Argument(help: "The machine's name or identifier.")
        var machine: String

        @Option(help: "off, to-guest, to-mac or both.")
        var clipboard: SharingArgument?

        @OptionGroup var output: OutputOptions

        func run() async throws {
            guard let clipboard else { throw ValidationError("Name a setting to change, such as --clipboard.") }
            let info = try await makeService().change(.clipboard(clipboard.sharing), of: machine)
            if output.json {
                try output.printJSON(info)
                return
            }
            print(info.clipboard.map(VirtualMachineToolbox.describe) ?? "Changed \(machine).")
        }
    }
}
