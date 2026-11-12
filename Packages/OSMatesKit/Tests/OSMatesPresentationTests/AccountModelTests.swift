import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// Settings > Account and the controls an edition leaves out, over osmatesd's decision (ADR-0164 points 13 and 18).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct AccountModelTests {
    static let day = Date(timeIntervalSince1970: 1_800_000_000)
    let source = FakeEditionSource()

    @Test func readsTheEditionOsmatesdDecided() async {
        let model = AccountModel(source: source)
        #expect(model.reading == .reading && model.entitlement == nil)

        await model.refresh()
        #expect(model.reading == .read(.free(.builtFromSource)))

        source.set(.pro())
        await model.refresh()
        #expect(model.entitlement == .pro())
        #expect(model.features.allSatisfy { $0.isIncluded })
        #expect(model.features.map(\.feature) == EditionFeature.allCases)
        #expect(source.reads == 2)
    }

    @Test func aFirstReadThatFailsSaysSoAndALaterFailureKeepsWhatWasRead() async {
        let model = AccountModel(source: source)
        source.fail(with: ServiceError.launchFailed("osmatesd"))
        await model.refresh()
        guard case .failed(let reason) = model.reading else {
            Issue.record("\(model.reading)")
            return
        }
        #expect(!reason.isEmpty)

        source.set(.pro())
        await model.refresh()
        source.fail(with: ServiceError.launchFailed("osmatesd"))
        await model.refresh()
        #expect(model.entitlement == .pro())
    }

    @Test func freeDisablesTurningAProFeatureOnAndNeverTurningItOff() async {
        let model = AccountModel(source: source)
        #expect(model.requirement(for: .keepMacAwake, isOn: false) == nil, "nothing is disabled before the read")
        #expect(model.leftOut.isEmpty)

        await model.refresh()
        #expect(model.leftOut == Set(EditionFeature.allCases))
        for feature in EditionFeature.allCases {
            let requirement = model.requirement(for: feature, isOn: false)
            #expect(requirement?.feature == feature)
            #expect(requirement?.actions == [.openPage(.plans), .accountSettings])
            #expect(model.requirement(for: feature, isOn: true) == nil, "\(feature) can always be turned off")
        }
        #expect(model.features.allSatisfy { !$0.isIncluded })
    }

    @Test func aLapsedMacOffersItsAccountFirst() async {
        source.set(.free(.account, lapse: .ended(on: Self.day)))
        let model = AccountModel(source: source)
        await model.refresh()

        #expect(model.requirement(for: .startAtLogin, isOn: false)?.actions == [.accountSettings, .openPage(.plans)])
    }

    @Test func proBetaAndTeamDisableNothing() async {
        let team = Entitlement(edition: .team, basis: .account, features: Set(EditionFeature.allCases))
        for entitlement in [Entitlement.pro(), .beta, team] {
            source.set(entitlement)
            let model = AccountModel(source: source)
            await model.refresh()
            for feature in EditionFeature.allCases {
                #expect(model.requirement(for: feature, isOn: false) == nil, "\(entitlement) \(feature)")
            }
            #expect(model.leftOut.isEmpty, "\(entitlement)")
        }
    }

    func until(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    // A first read that failed, as when osmatesd was not registered yet, leaves Sparkle's checks waiting; the next one
    // reads again and runs once it is read.
    @Test func aFailedFirstReadIsReadAgainAtSparklesNextCheck() async throws {
        let sparkle = FakeSparkleUpdater()
        let updater = SoftwareUpdater(
            sparkle: sparkle, channel: nil, suite: "com.osmates.tests.account.\(UUID().uuidString)")
        updater.start(betaToken: nil)
        source.fail(with: ServiceError.launchFailed("osmatesd"))
        let model = AccountModel(source: source, updater: updater)
        await model.refresh()
        #expect(updater.coverage == .unread)

        source.set(.pro(updatesThrough: Self.day))
        #expect(!updater.mayCheck(inBackground: true))
        try await until { sparkle.resets == 1 }
        #expect(source.reads == 2 && model.entitlement == .pro(updatesThrough: Self.day))
        #expect(updater.coverage == .through(Self.day) && updater.mayCheck(inBackground: true))
    }

    @Test func aReadGivesSparkleTheYearOfUpdates() async {
        let updater = SoftwareUpdater(
            sparkle: FakeSparkleUpdater(), channel: nil, suite: "com.osmates.tests.account.\(UUID().uuidString)")
        source.set(.pro(updatesThrough: Self.day))
        let model = AccountModel(source: source, updater: updater)
        #expect(updater.coverage == .unread)

        await model.refresh()
        #expect(updater.coverage == .through(Self.day))
    }

    // A machine's window opens Settings > Account in the app through this link, and nothing else matches it.
    @Test func theSettingsLinkIsTheAccountsAlone() throws {
        #expect(AccountModel.settingsLink.absoluteString == "osmates://account")
        #expect(AccountModel.isSettingsLink(AccountModel.settingsLink))
        #expect(AccountModel.isSettingsLink(try #require(URL(string: "OSMATES://account"))))
        for other in [
            "osmates://account/x", "osmates://account?pane=plans", "osmates://account#x", "osmates://update",
            "other://account", "osmates://user@account", "osmates://machine/\(VirtualMachineID())/settings",
        ] {
            #expect(!AccountModel.isSettingsLink(try #require(URL(string: other))), "\(other)")
        }
        #expect(UpdateModel.isLink(AccountModel.settingsLink) == false)
    }
}
