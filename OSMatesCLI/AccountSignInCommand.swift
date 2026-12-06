import ArgumentParser
import Foundation
import OSMatesClients
import OSMatesPlatform

struct AccountSignInCommand: AsyncParsableCommand, JSONCommand {
    static let configuration = CommandConfiguration(
        commandName: "sign-in",
        abstract: "Sign this Mac in to its TablePro Account.",
        discussion: """
            At the Mac's screen, OSMates opens its sign-in page, and the command waits up to 10 minutes for the \
            sign-in to finish there. Over SSH, or with --device, it prints the account's page and a code: open the \
            page in any browser and enter the code. Control-C cancels a sign-in with a code, and stops the wait for \
            the page OSMates opened. Over SSH while nobody is logged in at the Mac's screen, the login keychain is \
            locked and the sign-in fails: log in at the Mac once, or use `osmates account import`, which needs no \
            keychain.
            """)

    @Flag(help: "Sign in with a code entered in any browser, also at the Mac's screen.")
    var device = false

    @OptionGroup var output: OutputOptions<AccountOverview>

    func run() async throws {
        let service = makeService()
        let interrupt = AccountSignInInterrupt(account: service)
        let source = onInterrupt { interrupt.press() }
        defer { source.cancel() }
        let route = AccountSignInRoute.choose(
            device: device, environment: ProcessInfo.processInfo.environment, onConsole: ConsoleSession.isOnConsole)
        let overview = try await AccountCommandLine(account: service, edition: service, teamReports: service).signIn(
            route, interrupt: interrupt,
            openApp: { try await AppLinkOpener.opening($0, in: CommandBuild.launchPath) },
            show: { printError($0) })
        try output.printOverview(overview)
    }
}
