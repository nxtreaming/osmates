import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0164: a refusal for the edition prints what needs Pro and why the Mac runs Free, then See Plans and Account
// Settings as commands, and exits 1.
@Suite struct EditionCommandLineTests {
    static let ended = Date(timeIntervalSince1970: 1_796_083_200)

    @Test func aProFeatureExitsOneWithThePlansAndTheAccount() {
        let explanation = ServiceError.editionRequired(.watchdog, .free(.account)).explanation
        #expect(
            CommandLineRecovery.lines(for: explanation) == [
                "osmates: Restarting a machine whose guest agent stopped answering needs OSMates Pro. This Mac runs "
                    + "OSMates Free.",
                "OSMates Pro and Team add it.",
                "To see what OSMates Pro and Team add: https://osmates.com/pricing",
                "To see this Mac's edition and account: osmates account",
            ])
        #expect(CommandLineRecovery.exitStatus(for: explanation.kind) == 1)
        #expect(explanation.code == "editionRequired")
    }

    // A Mac that had Pro sees its account first; its settings stay for a renewal.
    @Test func aLapsedMacOffersItsAccountFirst() {
        let explanation = ServiceError.editionRequired(
            .recordingExport, .free(.account, lapse: .ended(on: Self.ended))
        ).explanation
        #expect(
            CommandLineRecovery.lines(for: explanation) == [
                "osmates: Exporting a recording needs OSMates Pro. This Mac runs OSMates Free: its license ended on "
                    + "2026-12-01.",
                "Its settings stay, and renewing Pro turns it on again.",
                "To see this Mac's edition and account: osmates account",
                "To see what OSMates Pro and Team add: https://osmates.com/pricing",
            ])
    }

    @Test func aBuildFromSourceSaysWhereProComesFrom() {
        let explanation = ServiceError.editionRequired(.testMatrix, .free(.builtFromSource)).explanation
        #expect(
            explanation.problem.description.hasSuffix("This Mac runs OSMates Free: this copy is built from source."))
        #expect(explanation.suggestion == "OSMates Pro comes with the app from osmates.com.")
    }

    // No refusal for the edition offers a trial, a purchase or anything but the plans and the account.
    @Test func everyRefusalOffersThePlansAndTheAccountOnly() {
        let refusals = ServiceErrorSamples.samples(of: .editionRequired)
        #expect(!refusals.isEmpty)
        for refusal in refusals {
            #expect(Set(refusal.explanation.actions).isSubset(of: [.openPage(.plans), .accountSettings]), "\(refusal)")
        }
    }

    // Every feature is in the help under the edition that adds it, so a new one needs no new words there.
    @Test func accountsHelpListsWhatEachEditionAdds() {
        let lines = AccountText.help.split(separator: "\n", omittingEmptySubsequences: false)
        let editions: [Substring] = [
            "OSMates Free is for any use. Every edition runs any number of machines at once, up to two of them macOS.",
            "Pro adds: Credentials, Recording export, Trajectories, Test matrix, Pushing templates, Watchdog "
                + "restarts, Updates finished without the app.",
            "Team adds to Pro: Audit export, Organization images, Your team's Macs on the web.",
        ]
        #expect(
            lines.filter { $0.hasPrefix("OSMates Free") || $0.hasPrefix("Pro adds") || $0.hasPrefix("Team adds") }
                == editions)
        for feature in EditionFeature.allCases {
            #expect(AccountText.help.contains(feature.title), "\(feature)")
        }
        #expect(AccountText.help.contains("what needs Pro or Team is refused from then on."))
    }

    // A build without the account says how one gets an account; a signed-in Mac shows its plan's year and word.
    @Test func accountPrintsTheEditionWhyAndHowABuildGetsAnAccount() {
        #expect(
            AccountText.lines(AccountOverview(account: .notInThisBuild, entitlement: .free(.builtFromSource))) == [
                "This Mac runs OSMates Free: this copy is built from source.",
                "Pro features: none",
                "Team features: none",
                "A build from source has no account. OSMates Pro and Team come with the app from osmates.com.",
            ])
        #expect(
            AccountText.lines(AccountOverview(account: .notInThisBuild, entitlement: .beta)) == [
                "This Mac runs OSMates Pro: before 1.0, a copy without account sign-in runs everything.",
                "Pro features: Credentials, Recording export, Trajectories, Test matrix, Pushing templates, "
                    + "Watchdog restarts, Updates finished without the app",
                "Team features: Audit export, Organization images, Your team's Macs on the web",
                "This copy has no account sign-in, and needs none before 1.0.",
            ])
        let pro = Entitlement(
            edition: .pro, basis: .account, features: [.testMatrix],
            updateWindows: [UpdateWindow(from: Self.ended.addingTimeInterval(-365 * 86_400), until: Self.ended)],
            validThrough: Self.ended)
        let signedIn = AccountStatus(
            availability: .signedIn, email: "ada@example.com",
            thisMac: AccountMac(id: FakeAccountService.thisMac.id, name: "Build Mac", isThisMac: true), macsInUse: 1,
            macLimit: 3, lastConfirmed: Self.ended)
        #expect(
            AccountText.lines(AccountOverview(account: signedIn, entitlement: pro), now: Self.ended) == [
                "This Mac runs OSMates Pro.",
                "Signed in as ada@example.com.",
                "This Mac: Build Mac. 1 of 3 Macs in use.",
                "Last confirmed: 2026-12-01",
                "Pro features: Test matrix",
                "Team features: none",
                "Pro on releases through: 2026-12-01",
                "Account confirmed through: 2026-12-01",
                "To list the account's Macs: osmates account macs",
                "To sign out: osmates account sign-out",
            ])
    }
}
