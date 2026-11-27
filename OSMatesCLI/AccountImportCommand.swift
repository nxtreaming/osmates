import ArgumentParser
import Foundation
import OSMatesClients

struct AccountImportCommand: AsyncParsableCommand, JSONCommand {
    static let configuration = CommandConfiguration(
        commandName: "import",
        abstract: "Activate this Mac without internet with an activation file.",
        discussion: """
            On account.osmates.com, Account > Macs > Add a Mac without internet makes the file for this Mac's \
            machine ID, which `osmates account machine-id` prints. The file holds the account's plan until it runs \
            out, signed in or not, and needs no keychain.
            """)

    @Argument(help: "The activation file.", completion: .file(extensions: ["jwt"]))
    var file: String

    @OptionGroup var output: OutputOptions<AccountOverview>

    func run() async throws {
        let path = URL(
            filePath: (file as NSString).expandingTildeInPath,
            relativeTo: URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory))
        try output.printOverview(try await AccountCommand.commandLine().importFile(at: path.absoluteURL))
    }
}
