import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesLicensing

// The license file the app shows in Settings > License, in the app's own defaults. None of it reaches osmatesd, and
// nothing in OSMates changes with it (ADR-0095).
struct LicenseCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "license",
        abstract: "Show, install or remove this Mac's OSMates license file.",
        discussion: """
            Companies, government and self-employed people who use OSMates for paid work pay per user for the builds \
            from osmates.com, and get a license file by email. OSMates works the same with or without one.
            """,
        subcommands: [Show.self, Install.self, Remove.self],
        defaultSubcommand: Show.self)

    struct Show: AsyncParsableCommand {
        // Named, so that --experimental-dump-help gives it as the default subcommand.
        static let configuration = CommandConfiguration(
            commandName: "show",
            abstract: "Show the license file on this Mac: who it's for, how many people and its dates.")

        @OptionGroup var output: OutputOptions

        func run() async throws {
            try output.show(makeLicensing().state(at: Date()))
        }
    }

    struct Install: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Install a license file, as opening it in Finder does.",
            discussion: """
                The file replaces the one on this Mac, unless it's an older file of the same license. A file that \
                isn't valid changes nothing.
                """)

        @Argument(help: "The .osmateslicense file.")
        var file: String

        @OptionGroup var output: OutputOptions

        func run() async throws {
            let licensing = makeLicensing()
            do throws(LicenseError) {
                try licensing.install(contents: await LicenseFileReader.read(URL(filePath: file)))
            } catch {
                printError("osmates: \(error)")
                throw ExitCode.failure
            }
            try output.show(licensing.state(at: Date()))
        }
    }

    struct Remove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Remove the license file from this Mac.")

        @OptionGroup var output: OutputOptions

        func run() async throws {
            let licensing = makeLicensing()
            do throws(LicenseError) {
                try licensing.remove()
            } catch {
                printError("osmates: \(error)")
                throw ExitCode.failure
            }
            try output.show(licensing.state(at: Date()))
        }
    }
}

// The app's preference domain by name, as workers read it, through the same adapters as the app.
func makeLicensing() -> Licensing {
    Licensing(
        store: PreferencesLicenseStore(
            suite: PreferencesLicenseStore.appDomain, domain: PreferencesLicenseStore.appDomain),
        verifier: SignedLicenseVerifier())
}

extension OutputOptions {
    fileprivate struct LicenseOutput: Encodable {
        struct Details: Encodable {
            var id: String
            var licensee: String
            var seats: Int
            var paidThrough: Date
            var validUntil: Date
            var standing: LicenseStanding?
        }

        var license: Details?
        var managed: Bool
        var problem: String?

        // A missing license and no problem are null, not left out.
        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(license, forKey: .license)
            try container.encode(managed, forKey: .managed)
            try container.encode(problem, forKey: .problem)
        }

        enum CodingKeys: String, CodingKey {
            case license, managed, problem
        }
    }

    // Dates, never a count of days.
    fileprivate func show(_ state: LicenseState) throws {
        if json {
            try printJSON(
                LicenseOutput(
                    license: state.license.map {
                        LicenseOutput.Details(
                            id: $0.id.uuidString.lowercased(), licensee: $0.licensee, seats: $0.seats,
                            paidThrough: $0.periodEnd, validUntil: $0.expiresAt, standing: state.standing)
                    }, managed: state.isManaged, problem: state.problem?.description))
            return
        }
        let date = Date.FormatStyle.dateTime.day().month(.wide).year()
        if let license = state.license {
            print("Licensed to: \(license.licensee)")
            print("People: \(license.seats)")
            if state.standing == .ended {
                print("Ended: \(license.expiresAt.formatted(date))")
            } else {
                print("Paid through: \(license.periodEnd.formatted(date))")
                print("Valid until: \(license.expiresAt.formatted(date))")
            }
        } else if let problem = state.problem {
            print(problem)
        } else {
            print("No license file on this Mac. OSMates works the same without one.")
        }
        if state.isManaged {
            print("Set by your organization.")
        }
    }
}
