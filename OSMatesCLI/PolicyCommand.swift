import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesXPC

struct PolicyCommand: AsyncParsableCommand, JSONCommand {
    static let configuration = CommandConfiguration(
        commandName: "policy",
        abstract: "Show the keys your organization manages through its MDM.",
        discussion: """
            An organization sets keys of the com.osmates.OSMates domain in a configuration profile. A managed key \
            wins over your settings in every edition, and a request it forbids fails with the key's name.
            """)

    @OptionGroup var output: OutputOptions<ManagedPolicyReport>

    func run() async throws {
        let policy = try await makeService().managedPolicy()
        if output.json {
            try output.printJSON(ManagedPolicyReport(policy))
            return
        }
        for line in PolicyText.lines(policy) {
            printNow(line)
        }
    }
}
