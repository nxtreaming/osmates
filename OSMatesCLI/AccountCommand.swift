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
        discussion: """
            osmatesd decides the edition at each check. The app from osmates.com with account sign-in follows its \
            account on every version, betas included. A copy without account sign-in, such as a build from source, \
            has no account: it runs everything before 1.0 and OSMates Free from 1.0. OSMates Free runs two machines \
            at once; Pro and Team add more machines, Start at Login, keeping the Mac awake, updates finished without \
            the app, watchdog restarts, recording export, credentials and agent sandboxes. Nothing that runs stops \
            when a license ends: its settings stay, and what needs Pro is refused from then on.
            """)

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
