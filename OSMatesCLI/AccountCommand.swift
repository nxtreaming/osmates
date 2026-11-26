import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesXPC

struct AccountCommand: AsyncParsableCommand, JSONCommand {
    static let configuration = CommandConfiguration(
        commandName: "account",
        abstract: "Show this Mac's edition, why it runs it, and what it adds to OSMates Free.",
        discussion: AccountText.help)

    @OptionGroup var output: OutputOptions<Entitlement>

    func run() async throws {
        let entitlement = try await makeService().entitlement()
        if output.json {
            try output.printJSON(entitlement)
            return
        }
        for line in AccountText.lines(entitlement) {
            printNow(line)
        }
    }
}
