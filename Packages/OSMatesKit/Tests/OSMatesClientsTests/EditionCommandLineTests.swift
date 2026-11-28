import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0164: a refusal for the edition prints what needs Pro and why the Mac runs Free, then See Plans and Account
// Settings as commands, and exits as the command line's kinds have it: 75 for the limit, 1 for a feature.
@Suite struct EditionCommandLineTests {
    static let ended = Date(timeIntervalSince1970: 1_796_083_200)

    @Test func aProFeatureExitsOneWithThePlansAndTheAccount() {
        let explanation = ServiceError.editionRequired(.keepMacAwake, .free(.account)).explanation
        #expect(
            CommandLineRecovery.lines(for: explanation) == [
                "osmates: Keeping the Mac awake while a machine runs needs OSMates Pro. This Mac runs OSMates Free.",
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
        let explanation = ServiceError.editionRequired(.startAtLogin, .free(.builtFromSource)).explanation
        #expect(
            explanation.problem.description.hasSuffix("This Mac runs OSMates Free: this copy is built from source."))
        #expect(explanation.suggestion == "OSMates Pro comes with the app from osmates.com.")
    }

    @Test func theLimitExitsSeventyFiveWithWaitFirst() {
        let explanation = ServiceError.editionMachineLimit(
            machine: "dev3", running: ["dev1", "dev2"], .free(.account), canWait: true
        ).explanation
        #expect(
            CommandLineRecovery.lines(for: explanation) == [
                "osmates: dev3 can't start while dev1 and dev2 run: OSMates Free runs two machines at once.",
                "Shut one of them down, or wait for one to stop. OSMates Pro runs any number.",
                "To start dev3 once a machine that runs stops: osmates vm start dev3 --queue",
                "To see what OSMates Pro and Team add: https://osmates.com/pricing",
            ])
        #expect(CommandLineRecovery.exitStatus(for: explanation.kind) == 75)
    }

    // No refusal for the edition offers a trial, a purchase or anything but the plans and the account.
    @Test func everyRefusalOffersThePlansAndTheAccountOnly() {
        let refusals = [ServiceError.EncodedCase.editionRequired, .editionMachineLimit].flatMap(
            ServiceErrorSamples.samples(of:))
        #expect(!refusals.isEmpty)
        for refusal in refusals {
            let actions = refusal.explanation.actions.filter {
                if case .start(_, _, true) = $0 { false } else { true }
            }
            #expect(Set(actions).isSubset(of: [.openPage(.plans), .accountSettings]), "\(refusal)")
        }
    }

    // Every feature is in the help under the edition that adds it, so a new one needs no new words there.
    @Test func accountsHelpListsWhatEachEditionAdds() {
        let lines = AccountText.help.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(
            lines.filter { $0.hasPrefix("OSMates Free") || $0.hasPrefix("Pro adds") || $0.hasPrefix("Team adds") } == [
                "OSMates Free runs two machines at once.",
                "Pro adds: More than two machines at once, Start at Login, Keep the Mac awake, Updates finished "
                    + "without the app, Watchdog restarts, Recording export, Credentials, Agent sandboxes, Making "
                    + "templates, Pushing templates, Test matrix, CI runners, Trajectories.",
                "Team adds to Pro: Organization policy, Audit export, Organization images.",
            ])
        for feature in EditionFeature.allCases {
            #expect(AccountText.help.contains(feature.title), "\(feature)")
        }
        #expect(AccountText.help.hasSuffix("what needs Pro or Team is refused from then on."))
    }

    // A build without the account says how one gets an account; a signed-in Mac shows its plan's year and word.
    @Test func accountPrintsTheEditionWhyAndHowABuildGetsAnAccount() {
        #expect(
            AccountText.lines(AccountOverview(account: .notInThisBuild, entitlement: .free(.builtFromSource))) == [
                "This Mac runs OSMates Free: this copy is built from source.",
                "Machines at once: 2",
                "Pro features: none",
                "Team features: none",
                "A build from source has no account. OSMates Pro and Team come with the app from osmates.com.",
            ])
        #expect(
            AccountText.lines(AccountOverview(account: .notInThisBuild, entitlement: .beta)) == [
                "This Mac runs OSMates Pro: before 1.0, a copy without account sign-in runs everything.",
                "Machines at once: any number",
                "Pro features: Agent sandboxes, CI runners, Keep the Mac awake, More than two machines at once, "
                    + "Credentials, "
                    + "Recording export, Start at Login, Pushing templates, Making templates, Test matrix, "
                    + "Trajectories, Updates finished without the app, "
                    + "Watchdog restarts",
                "Team features: Audit export, Organization policy, Organization images",
                "This copy has no account sign-in, and needs none before 1.0.",
            ])
        let pro = Entitlement(
            edition: .pro, basis: .account, features: [.moreMachines],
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
                "Machines at once: any number",
                "Pro features: More than two machines at once",
                "Team features: none",
                "Pro on releases through: 2026-12-01",
                "Account confirmed through: 2026-12-01",
                "To list the account's Macs: osmates account macs",
                "To sign out: osmates account sign-out",
            ])
    }
}
