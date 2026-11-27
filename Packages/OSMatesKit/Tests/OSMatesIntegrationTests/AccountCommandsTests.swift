import Foundation
import OSMatesClients
import OSMatesDomain
import Testing

// Debug osmatesd's TestAccount default names the status it answers with, so no account service or keychain is reached.
extension IntegrationTests {
    @Suite(.serialized) struct AccountCommands {
        let environment = IntegrationEnvironment.current

        static let machineID = String(repeating: "ab", count: 32)

        static func decoded<Value: Decodable>(_ type: Value.Type, _ output: String) throws -> Value {
            try PublishedJSON.decoder().decode(type, from: Data(output.utf8))
        }

        // Standard error's last line, the error object of --json.
        static func error(_ ended: IntegrationEnvironment.Finished) throws -> CommandLineError.Body {
            let last = try #require(ended.errors.split(whereSeparator: \.isNewline).last)
            return try JSONDecoder().decode(CommandLineError.self, from: Data(last.utf8)).error
        }

        func restartDaemon(_ environment: IntegrationEnvironment) throws {
            try environment.run(
                URL(filePath: "/bin/launchctl"), "kickstart", "-k",
                "gui/\(getuid())/\(IntegrationEnvironment.daemonLabel)")
        }

        @Test(.timeLimit(.minutes(5))) func theCommandLineReachesTheAccountAsThePerson() throws {
            let environment = try #require(environment)
            let cli = environment.cli
            let mac = try #require(AccountMacID("dev_01jbvh7pn9e3sv4bzq4rqk4kzh"))
            let fileRunsOut = Date.now.addingTimeInterval(30 * 24 * 60 * 60)
            let signedIn = AccountStatus(
                availability: .signedIn, accountID: AccountID("acct_01jbvh7pn9e3sv4bzq4rqk4kzh"),
                email: "it@example.com",
                thisMac: AccountMac(
                    id: mac, name: "Integration Mac", licensedSince: .now, offlineUntil: fileRunsOut, isThisMac: true),
                macsInUse: 1, macLimit: 3, machineID: Self.machineID, lastConfirmed: .now)
            try FileManager.default.createDirectory(at: environment.workDirectory, withIntermediateDirectories: true)
            let file = environment.workDirectory.appending(path: "account-\(UUID().uuidString).json")
            let activation = environment.workDirectory.appending(path: "activation-\(UUID().uuidString).jwt")
            try JSONEncoder().encode(signedIn).write(to: file)
            try Data("not a token".utf8).write(to: activation)
            try environment.writeDefault(IntegrationEnvironment.daemonLabel, "TestAccount", file.path)
            try restartDaemon(environment)
            defer {
                environment.deleteDefault(IntegrationEnvironment.daemonLabel, "TestAccount")
                try? restartDaemon(environment)
                try? FileManager.default.removeItem(at: file)
                try? FileManager.default.removeItem(at: activation)
            }

            let shown = try Self.decoded(AccountOverview.self, environment.run(cli, "account", "--json"))
            #expect(shown.account.accountID == signedIn.accountID && shown.account.email == "it@example.com")
            #expect(shown.account.thisMac?.id == mac && shown.account.macsInUse == 1 && shown.account.macLimit == 3)
            #expect(try environment.run(cli, "account").contains("Signed in as it@example.com."))
            let macs = try Self.decoded([AccountMac].self, environment.run(cli, "account", "macs", "--json"))
            #expect(macs.map(\.id) == [mac] && macs.first?.isThisMac == true)
            let refreshed = try Self.decoded(AccountOverview.self, environment.run(cli, "account", "refresh", "--json"))
            #expect(refreshed.account.availability == .signedIn)
            #expect(try environment.run(cli, "account", "machine-id") == Self.machineID + "\n")
            let id = try Self.decoded(AccountMachineID.self, environment.run(cli, "account", "machine-id", "--json"))
            #expect(id.machineID == Self.machineID)

            // Refused before osmatesd hears of it, while the activation file holds this Mac's place.
            for arguments in [["sign-out", "--remove-this-mac"], ["remove-mac", mac.rawValue]] {
                let refused = try IntegrationEnvironment.finished(cli, ["account"] + arguments + ["--json"])
                #expect(refused.status == 1, "\(arguments): \(refused.errors)")
                let error = try Self.error(refused)
                #expect(error.code == "accountMacHeldOffline", "\(arguments)")
                #expect(error.actions.map(\.command) == ["osmates account sign-out"], "\(arguments)")
            }
            let held = try IntegrationEnvironment.finished(cli, ["account", "sign-out", "--remove-this-mac"])
            #expect(
                held.errors.contains(
                    "To sign out and leave this Mac on the account until then: osmates account sign-out"),
                "\(held.errors)")

            // osmatesd writes the signed-out status back to the file.
            let signedOut = try Self.decoded(
                AccountOverview.self, environment.run(cli, "account", "sign-out", "--json"))
            #expect(signedOut.account.availability == .signedOut && signedOut.account.machineID == Self.machineID)
            // TestAccount reads and writes the file with Foundation's default coders.
            let after = try JSONDecoder().decode(AccountStatus.self, from: Data(contentsOf: file))
            #expect(after.availability == .signedOut)
            #expect(try environment.run(cli, "account").contains("Not signed in."))

            // osmatesd's own refusals, as ServiceErrors across XPC: TestAccount takes no file and reaches no service.
            let macsSignedOut = try IntegrationEnvironment.finished(cli, ["account", "macs", "--json"])
            #expect(macsSignedOut.status == 1)
            let required = try Self.error(macsSignedOut)
            #expect(required.code == "accountSignInRequired")
            #expect(required.actions.compactMap(\.command).contains("osmates account sign-in"))
            let imported = try IntegrationEnvironment.finished(
                cli, ["account", "import", activation.path(percentEncoded: false), "--json"])
            #expect(imported.status == 65)
            #expect(try Self.error(imported).code == "accountFileRefused")
            let code = try IntegrationEnvironment.finished(cli, ["account", "sign-in", "--device", "--json"])
            #expect(code.status == 75, "\(code.errors)")
            #expect(try Self.error(code).code == "accountSignInFailed")
            #expect(code.outputData.isEmpty)
        }
    }
}
