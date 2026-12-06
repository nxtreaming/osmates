import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// Settings > Account and the controls an edition leaves out, over osmatesd's decision and its account (ADR-0164).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct AccountModelTests {
    static let day = Date(timeIntervalSince1970: 1_800_000_000)
    static let year = [UpdateWindow(from: day.addingTimeInterval(-365 * 86_400), until: day)]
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

    struct Reports: TeamMacReportReading {
        var view: TeamMacReportView

        func teamReport() -> TeamMacReportView { view }
    }

    // The report to the team shows only when the organization names one, and never in a build without the account.
    @Test func readsTheReportToTheTeamTheOrganizationNames() async {
        let account = FakeAccountService(status: FakeAccountService.signedIn)
        let view = TeamMacReportView(
            team: TeamMacReportSamples.team,
            state: TeamMacReportState(team: TeamMacReportSamples.team, teamName: "Acme", status: .waiting),
            report: TeamMacReportSamples.full, kind: .preview)
        let model = AccountModel(
            source: source, account: account, teamReports: Reports(view: view), web: FakeWebAuthentication(.open))
        await model.refresh()
        #expect(model.team == view)
        let none = AccountModel(
            source: source, account: account, teamReports: Reports(view: .none), web: FakeWebAuthentication(.open))
        await none.refresh()
        #expect(none.team == nil)
        let build = AccountModel(
            source: source, account: UnavailableAccount(), teamReports: Reports(view: view),
            web: FakeWebAuthentication(.open))
        await build.refresh()
        #expect(build.team == nil)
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
        #expect(model.requirement(for: .watchdog, isOn: false) == nil, "nothing is disabled before the read")

        await model.refresh()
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

        #expect(model.requirement(for: .watchdog, isOn: false)?.actions == [.accountSettings, .openPage(.plans)])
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
        }
    }

    // A first read that failed, as when osmatesd was not registered yet, leaves Sparkle's checks waiting; the next one
    // reads again and runs once it is read.
    @Test func aFailedFirstReadIsReadAgainAtSparklesNextCheck() async throws {
        let sparkle = FakeSparkleUpdater()
        let updater = SoftwareUpdater(
            sparkle: sparkle, channel: nil, running: "0.3.0", suite: "com.osmates.tests.account.\(UUID().uuidString)")
        updater.start()
        source.fail(with: ServiceError.launchFailed("osmatesd"))
        let model = AccountModel(source: source, updater: updater)
        await model.refresh()
        #expect(updater.coverage == .unread)

        source.set(.pro(updateWindows: Self.year))
        #expect(!updater.mayCheck(inBackground: true))
        try await eventually(timeout: .seconds(5)) { sparkle.events.last == .checkedInBackground }
        #expect(source.reads == 2 && model.entitlement == .pro(updateWindows: Self.year))
        #expect(updater.coverage == .within(Self.year) && updater.mayCheck(inBackground: true))
    }

    @Test func aReadGivesSparkleTheYearOfUpdates() async {
        let updater = SoftwareUpdater(
            sparkle: FakeSparkleUpdater(), channel: nil, running: "0.3.0",
            suite: "com.osmates.tests.account.\(UUID().uuidString)")
        source.set(.pro(updateWindows: Self.year))
        let model = AccountModel(source: source, updater: updater)
        #expect(updater.coverage == .unread)

        await model.refresh()
        #expect(updater.coverage == .within(Self.year))
    }
}

// The account's forms, its Macs and the steps that change it, over FakeAccountService as osmatesd's account.
extension AccountModelTests {
    static let attic: AccountMac = {
        guard let id = AccountMacID("dev_01jbvh7pn9e3sv4bzq4rqk4m01") else { preconditionFailure("A sample Mac's ID.") }
        return AccountMac(
            id: id, name: "Attic", lastSeen: Date(timeIntervalSince1970: 1_700_000_000),
            licensedSince: Date(timeIntervalSince1970: 1_690_000_000))
    }()

    func pane(_ account: FakeAccountService, now: Date = AccountModelTests.day) -> AccountModel {
        AccountModel(source: account, account: account, web: FakeWebAuthentication(.open), now: { now })
    }

    static func signedIn(offlineUntil: Date?) -> AccountStatus {
        var status = FakeAccountService.signedIn
        status.thisMac?.offlineUntil = offlineUntil
        return status
    }

    static func held(_ mac: AccountMac, until: Date?) -> AccountMac {
        var mac = mac
        mac.offlineUntil = until
        return mac
    }

    @Test func readsTheAccountOsmatesdHoldsBesideTheEdition() async {
        let account = FakeAccountService()
        let model = pane(account)
        #expect(model.status == nil && !model.offersSignIn && !model.isSignedIn)

        await model.refresh()
        #expect(model.status == FakeAccountService.signedOut && model.entitlement == .free(.account))
        #expect(model.offersSignIn && !model.isSignedIn && !model.canRemoveThisMacOnSignOut)
        #expect(model.status?.machineID == FakeHostIdentity.sampleID, "an activation file is made for it")

        account.set(FakeAccountService.signedIn, entitlement: .pro())
        await model.refresh()
        #expect(model.isSignedIn && !model.offersSignIn && model.entitlement == .pro())
        #expect(model.status?.email == "ada@example.com" && model.status?.thisMac == FakeAccountService.thisMac)
        #expect(model.status?.macsInUse == 2 && model.status?.macLimit == 3)
    }

    @Test func aProblemIsTheStatussOwnAndAFailedReadKeepsTheLast() async {
        var stale = FakeAccountService.signedIn
        stale.problem = .unreachable(since: Self.day)
        let account = FakeAccountService(status: stale, entitlement: .pro())
        let model = pane(account)
        await model.refresh()
        #expect(model.isSignedIn && model.status?.problem == .unreachable(since: Self.day))

        account.fail(.status, with: ServiceError.launchFailed("osmatesd"))
        account.set(FakeAccountService.signedOut)
        await model.refresh()
        #expect(model.status == stale)
    }

    @Test func aBuildWithoutTheAccountOffersNothingAndSaysWhyAStepFails() async {
        let model = AccountModel(source: source)
        await model.refresh()
        #expect(model.status == .notInThisBuild && !model.offersSignIn && !model.isSignedIn)

        await model.signIn()
        #expect(model.failure == nil && !model.isSigningIn)
        await model.refreshAccount()
        #expect(model.failure?.action == .refresh)
        #expect(model.failure?.error as? ServiceError == .accountUnavailable)
    }

    @Test func removesThisMacOnSignOutOnlyOnceItsActivationFileRanOut() async {
        let until = Self.day.addingTimeInterval(86_400)
        let account = FakeAccountService(status: Self.signedIn(offlineUntil: until), entitlement: .pro())
        let model = pane(account)
        await model.refresh()
        #expect(model.thisMacOfflineUntil == until && !model.canRemoveThisMacOnSignOut)
        #expect(!model.canRemove(Self.held(FakeAccountService.thisMac, until: until)))

        await model.signOut(removingThisMac: true)
        #expect(model.failure?.action == .signOut)
        #expect(model.failure?.error as? ServiceError == .accountMacHeldOffline(name: "Build Mac", until: until))
        #expect(account.calls.isEmpty && model.isSignedIn)

        account.set(Self.signedIn(offlineUntil: Self.day))
        await model.refresh()
        #expect(model.thisMacOfflineUntil == nil && model.canRemoveThisMacOnSignOut)

        await model.signOut(removingThisMac: true)
        #expect(account.calls == [.signOut(removingThisMac: true)])
        #expect(model.failure == nil && !model.isSignedIn && model.entitlement == .free(.account))
        #expect(!account.accountMacs.contains { $0.isThisMac })
    }

    @Test func aSignOutWhoseRevokeFailedSaysSoAndStillSignsOut() async {
        let account = FakeAccountService(status: FakeAccountService.signedIn, entitlement: .pro())
        account.failRevokes()
        let model = pane(account)
        await model.refresh()

        await model.signOut(removingThisMac: false)
        #expect(account.calls == [.signOut(removingThisMac: false)])
        #expect(model.offersSignIn && model.status?.problem == .revokeFailed && model.failure == nil)
        #expect(model.status?.machineID == FakeHostIdentity.sampleID)
        #expect(account.accountMacs.contains { $0.isThisMac }, "this Mac keeps its place")
    }

    @Test func listsThisMacFirstThenTheMostRecentlySeenAndRemovesAnother() async {
        let account = FakeAccountService(
            status: FakeAccountService.signedIn, entitlement: .pro(),
            macs: [Self.attic, FakeAccountService.otherMac, FakeAccountService.thisMac])
        let model = pane(account)
        await model.refresh()
        #expect(model.macs == nil)

        await model.readMacs()
        #expect(model.macs?.map(\.name) == ["Build Mac", "Studio", "Attic"] && model.macsProblem == nil)

        await model.remove(FakeAccountService.otherMac)
        #expect(account.calls == [.macs, .removeMac(FakeAccountService.otherMac.id), .macs])
        #expect(model.macs?.map(\.name) == ["Build Mac", "Attic"] && model.failure == nil && model.isSignedIn)
    }

    // Removing another Mac is how a Mac limit clears: this Mac asks the account at once and takes the freed place.
    @Test func aRemovalEndsTheMacLimitAtOnce() async {
        var placeless = FakeAccountService.signedIn
        placeless.thisMac = nil
        placeless.macsInUse = 3
        let account = FakeAccountService(
            status: placeless, entitlement: .free(.account, lapse: .macLimit(holders: ["Studio", "Attic"])),
            macs: [FakeAccountService.otherMac, Self.attic])
        account.refreshes(to: FakeAccountService.signedIn, entitlement: .pro())
        let model = pane(account)
        await model.refresh()

        await model.remove(Self.attic)
        #expect(account.calls == [.removeMac(Self.attic.id), .refresh, .macs])
        #expect(model.failure == nil && model.entitlement == .pro())
        #expect(model.status?.thisMac == FakeAccountService.thisMac)
    }

    // Signed out, a Pro or Team edition is the activation file's, until this Mac's hold or the file's end.
    @Test func aSignedOutMacOnAnActivationFileSaysUntilWhen() async {
        let end = Self.day.addingTimeInterval(30 * 86_400)
        let account = FakeAccountService(entitlement: .pro(validThrough: end))
        let model = pane(account)
        await model.refresh()
        #expect(model.offersSignIn && model.activatedUntil == end)

        var held = FakeAccountService.signedOut
        held.thisMac = Self.held(FakeAccountService.thisMac, until: Self.day.addingTimeInterval(86_400))
        account.set(held)
        await model.refresh()
        #expect(model.activatedUntil == Self.day.addingTimeInterval(86_400))

        account.set(FakeAccountService.signedOut, entitlement: .free(.account))
        await model.refresh()
        #expect(model.activatedUntil == nil)
        account.set(Self.signedIn(offlineUntil: end), entitlement: .pro(validThrough: end))
        await model.refresh()
        #expect(model.activatedUntil == nil, "signed in, the account holds the plan")
    }

    @Test func aMacItsActivationFileHoldsStaysAndRemovingThisMacSignsItOut() async {
        let held = Self.held(FakeAccountService.otherMac, until: Self.day.addingTimeInterval(30 * 86_400))
        let account = FakeAccountService(
            status: FakeAccountService.signedIn, entitlement: .pro(), macs: [FakeAccountService.thisMac, held])
        let model = pane(account)
        await model.refresh()
        #expect(!model.canRemove(held) && model.canRemove(FakeAccountService.thisMac))
        #expect(model.canRemove(Self.held(FakeAccountService.otherMac, until: Self.day)))

        await model.remove(held)
        #expect(model.failure?.action == .removeMac)
        #expect(
            model.failure?.error as? ServiceError
                == .accountMacHeldOffline(name: "Studio", until: Self.day.addingTimeInterval(30 * 86_400)))
        #expect(account.calls.isEmpty)

        await model.remove(FakeAccountService.thisMac)
        #expect(account.calls == [.signOut(removingThisMac: true)])
        #expect(model.offersSignIn && model.macs == nil)
    }

    @Test func aListThatFailsSaysWhyAndAFailedRemovalKeepsTheList() async {
        let account = FakeAccountService(status: FakeAccountService.signedIn, entitlement: .pro())
        let model = pane(account)
        await model.refresh()
        account.fail(.macs, with: ServiceError.accountUnreachable)

        await model.readMacs()
        #expect(model.macs == nil && model.macsProblem as? ServiceError == .accountUnreachable)

        account.succeed(.macs)
        await model.readMacs()
        #expect(model.macs?.count == 2 && model.macsProblem == nil)

        account.fail(.removeMac, with: ServiceError.accountUnreachable)
        await model.remove(FakeAccountService.otherMac)
        #expect(model.failure?.action == .removeMac && model.failure?.error as? ServiceError == .accountUnreachable)
        #expect(model.macs?.count == 2)
    }

    @Test func refreshAsksTheAccountAndReadsTheEditionAgain() async {
        let account = FakeAccountService(
            status: FakeAccountService.signedIn, entitlement: .free(.account, lapse: .macLimit(holders: ["Studio"])))
        let model = pane(account)
        await model.refresh()

        account.set(FakeAccountService.signedIn, entitlement: .pro())
        await model.refreshAccount()
        #expect(account.calls == [.refresh] && model.entitlement == .pro() && model.failure == nil)

        account.fail(.refresh, with: ServiceError.accountUnreachable)
        await model.refreshAccount()
        #expect(model.failure?.action == .refresh && model.failure?.error as? ServiceError == .accountUnreachable)
        #expect(model.isSignedIn && model.entitlement == .pro())
    }

    @Test func importsAnActivationFileAndRefusesALargerOneUnsent() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-account-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let account = FakeAccountService()
        let model = pane(account)
        await model.refresh()

        let large = folder.appending(path: "large.jwt")
        try Data(repeating: 0x41, count: AccountFile.maximumSize + 1).write(to: large)
        #expect(await model.importFile(at: large) == false)
        #expect(model.failure?.action == .importFile)
        #expect(model.failure?.error as? ServiceError == .accountFileRefused(.notOSMates))
        #expect(await model.importFile(at: folder.appending(path: "missing.jwt")) == false)
        #expect(model.failure?.action == .importFile)
        #expect(account.calls.isEmpty && model.offersSignIn)

        let file = folder.appending(path: "osmates-offline-6dd629f38e8b.jwt")
        let contents = Data(repeating: 0x41, count: AccountFile.maximumSize)
        try contents.write(to: file)
        #expect(await model.importFile(at: file), "its sheet closes")
        #expect(account.calls == [.importFile(contents)])
        #expect(model.failure == nil && model.isSignedIn && model.entitlement == .pro())

        account.fail(.importFile, with: ServiceError.accountFileRefused(.otherMac))
        #expect(await model.importFile(at: file) == false, "a file osmatesd refuses keeps its sheet open")
        #expect(model.failure?.error as? ServiceError == .accountFileRefused(.otherMac))
    }

    // What the pane and the Macs sheet show as held is what the model's clock says, never the Mac's own.
    @Test func aMacIsHeldOnlyWhileItsFileRunsByTheModelsClock() async {
        let account = FakeAccountService(status: Self.signedIn(offlineUntil: Self.day), entitlement: .pro())
        let model = pane(account, now: Self.day)
        await model.refresh()
        let later = Self.day.addingTimeInterval(1)
        #expect(model.heldOffline(Self.held(FakeAccountService.otherMac, until: later)) == later)
        #expect(model.heldOffline(Self.held(FakeAccountService.otherMac, until: Self.day)) == nil, "it ran out")
        #expect(model.heldOffline(FakeAccountService.otherMac) == nil)
        #expect(model.thisMacOfflineUntil == nil && model.canRemoveThisMacOnSignOut)
    }
}
