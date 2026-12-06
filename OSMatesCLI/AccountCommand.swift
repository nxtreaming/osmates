import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesXPC

// This Mac's edition and account, which osmatesd alone signs in to and holds the tokens of (ADR-0164).
struct AccountCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "account",
        abstract: "Show this Mac's edition and account, sign in or out, and activate it without internet.",
        discussion: AccountText.help,
        subcommands: [
            Show.self, AccountSignInCommand.self, SignOut.self, AccountMacsCommand.self, AccountRemoveMacCommand.self,
            Refresh.self, MachineID.self, AccountImportCommand.self, Report.self,
        ],
        defaultSubcommand: Show.self)

    static func commandLine() -> AccountCommandLine {
        let service = makeService()
        return AccountCommandLine(account: service, edition: service, teamReports: service)
    }

    struct Show: AsyncParsableCommand, JSONCommand {
        // Named, so that --experimental-dump-help gives it as the default subcommand.
        static let configuration = CommandConfiguration(
            commandName: "show", abstract: "Show this Mac's edition, why it runs it, and its account.")

        @OptionGroup var output: OutputOptions<AccountOverview>

        func run() async throws {
            try output.printOverview(try await AccountCommand.commandLine().overview())
        }
    }

    struct SignOut: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            commandName: "sign-out",
            abstract: "Sign this Mac out of its account.",
            discussion: """
                This Mac then runs OSMates Free until it signs in again, unless an activation file holds its plan, \
                and machines that run keep running. It keeps its place on the account unless --remove-this-mac frees \
                it. The account can't remove a Mac while its activation file holds, so --remove-this-mac is refused \
                until this Mac's file runs out.
                """)

        @Flag(help: "Also remove this Mac from the account, which frees its place for another Mac.")
        var removeThisMac = false

        @OptionGroup var output: OutputOptions<AccountOverview>

        func run() async throws {
            try output.printOverview(try await AccountCommand.commandLine().signOut(removingThisMac: removeThisMac))
        }
    }

    struct Refresh: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            commandName: "refresh", abstract: "Ask the account service now rather than at osmatesd's next daily check.")

        @OptionGroup var output: OutputOptions<AccountOverview>

        func run() async throws {
            try output.printOverview(try await AccountCommand.commandLine().refresh())
        }
    }

    struct Report: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            commandName: "report",
            abstract: "Print the report this Mac sends its team, exactly as it goes.",
            discussion: """
                Your organization names the team with the managed key OrganizationTeam. Once you are signed in and an \
                admin of the team approves this Mac, it sends the team one report a day: the app, the Mac, the \
                managed keys in force, how the last daily audit export went, the number of temporary machines and \
                each other machine's system, version, source and settings. It never holds a machine's name, a path \
                or what a guest wrote. Before the first report this prints what one holds now, and nothing is sent.
                """)

        @OptionGroup var output: OutputOptions<TeamMacReportView>

        func run() async throws {
            let view = try await AccountCommand.commandLine().teamReport()
            if output.json {
                try output.printJSON(view)
                return
            }
            for line in try AccountText.report(view) {
                printNow(line)
            }
        }
    }

    struct MachineID: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            commandName: "machine-id",
            abstract: "Print the machine ID that an activation file is made for.",
            discussion: """
                The machine ID is derived from the Mac's hardware UUID, which never leaves the Mac. On the TablePro \
                Account, Devices > Create offline file makes an activation file for it, and `osmates account import` \
                takes the file.
                """)

        @OptionGroup var output: OutputOptions<AccountMachineID>

        func run() async throws {
            let id = try await AccountCommand.commandLine().machineID()
            if output.json {
                try output.printJSON(id)
                return
            }
            printNow(id.machineID)
        }
    }
}

extension JSONOutput where Output == AccountOverview {
    func printOverview(_ overview: AccountOverview) throws {
        if json {
            try printJSON(overview)
            return
        }
        for line in AccountText.lines(overview) {
            printNow(line)
        }
    }
}
