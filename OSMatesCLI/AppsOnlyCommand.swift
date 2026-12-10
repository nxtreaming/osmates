import ArgumentParser
import Foundation
import OSMatesClients
import OSMatesDomain
import OSMatesMCP

extension VirtualMachineCommand {
    struct AppsOnly: AsyncParsableCommand, JSONCommand, CommandExitStatuses {
        static let exitStatuses = [ExitStatus.checkFailed]

        static let configuration = CommandConfiguration(
            commandName: "apps-only",
            abstract: "Show a running Windows machine's apps in Mac windows of their own, without its desktop.",
            discussion: """
                Windows machines on the OSMates engine only. On, each window of the guest's apps becomes a Mac window \
                at its place, and the machine's window hides; off shows the desktop in the machine's window again. \
                The machine refuses when no agent answers, nobody is signed in, or the screen is smaller than 1024 by \
                720 points; the command then says why and exits 1. A Windows app's own app in Applications starts \
                the machine this way when it is off.

                Examples:
                $ osmates vm apps-only win on
                $ osmates vm apps-only win off
                """)

        @Argument(help: MachineArgument.help)
        var machine: String

        @Argument(help: "on or off.")
        var state: Switch

        @OptionGroup var output: OutputOptions<SeamlessState>

        enum Switch: String, ExpressibleByArgument, CaseIterable {
            case on
            case off
        }

        func run() async throws {
            let state = try await makeService().setSeamless(machine: machine, on: self.state == .on)
            if output.json {
                try output.printJSON(state)
            } else {
                print(VirtualMachineToolbox.describe(state))
            }
            if self.state == .on, !state.on {
                let reason = state.reason ?? "\(state.machine) kept its desktop in its window."
                throw CommandLineFailure.checkFailed(Explanation(problem: HostText(host: reason)))
            }
        }
    }
}
