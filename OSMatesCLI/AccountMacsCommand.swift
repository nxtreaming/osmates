import ArgumentParser
import Foundation
import OSMatesClients
import OSMatesDomain

struct AccountMacsCommand: AsyncParsableCommand, JSONCommand {
    static let configuration = CommandConfiguration(
        commandName: "macs",
        abstract: "List the Macs that use the account, this Mac first.",
        discussion: """
            The account's plan runs on a few Macs at a time. A Mac activated without internet keeps its place until \
            its file runs out.
            """)

    @OptionGroup var output: OutputOptions<[AccountMac]>

    func run() async throws {
        let macs = try await AccountCommand.commandLine().macs()
        if output.json {
            try output.printJSON(macs)
            return
        }
        for line in AccountText.lines(macs) {
            printNow(line)
        }
    }
}

struct AccountRemoveMacCommand: AsyncParsableCommand, JSONCommand {
    static let configuration = CommandConfiguration(
        commandName: "remove-mac",
        abstract: "Remove a Mac from the account, which frees its place for another Mac.",
        discussion: """
            The Mac signs out the next time it checks the account. Removing this Mac signs it out at once, as \
            `osmates account sign-out --remove-this-mac` does. A Mac activated without internet can't be removed \
            until its file runs out. When this Mac held none of the account's places, it takes the one freed.
            """)

    @Argument(help: "The Mac's name or ID, as `osmates account macs` lists it.")
    var mac: String

    @OptionGroup var output: OutputOptions<AccountOverview>

    func run() async throws {
        let json = output.json
        let overview = try await AccountCommand.commandLine().removeMac(mac) { line in
            if !json {
                printNow(line)
            }
        }
        try output.printOverview(overview)
    }
}
