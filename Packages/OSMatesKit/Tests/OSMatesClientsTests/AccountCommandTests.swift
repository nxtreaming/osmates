import Foundation
import OSMatesAPI
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

// `osmates account` and its subcommands over the account port, as osmatesd answers them (ADR-0164).
@Suite(.timeLimit(.minutes(1))) struct AccountCommandTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let fileRunsOut = Date(timeIntervalSince1970: 1_827_619_200)
    static let repository = ReferenceVocabulary.repository(of: #filePath)

    final class Shown: Sendable {
        private let lines = Mutex<[String]>([])

        func show(_ line: String) {
            lines.withLock { $0.append(line) }
        }

        var all: [String] {
            lines.withLock { $0 }
        }
    }

    static func commands(_ account: any AccountService & EditionSource) -> AccountCommandLine {
        AccountCommandLine(account: account, edition: account, now: { now })
    }

    static var heldOffline: AccountStatus {
        var status = FakeAccountService.signedIn
        status.thisMac?.offlineUntil = fileRunsOut
        return status
    }

    static let pro = Entitlement(
        edition: .pro, basis: .account, features: [.moreMachines],
        updateWindows: [UpdateWindow(from: fileRunsOut.addingTimeInterval(-365 * 86_400), until: fileRunsOut)],
        validThrough: fileRunsOut)

    func failure(_ body: () async throws -> some Any) async -> CommandLineFailure? {
        do {
            _ = try await body()
            Issue.record("It went on.")
        } catch let failure as CommandLineFailure {
            return failure
        } catch {
            Issue.record("\(error)")
        }
        return nil
    }

    // MARK: Sign-in

    @Test func theAppSignsInAtTheScreenAndACodeEverywhereElse() {
        #expect(AccountSignInRoute.choose(device: false, environment: [:], onConsole: true) == .app)
        #expect(AccountSignInRoute.choose(device: true, environment: [:], onConsole: true) == .deviceCode)
        #expect(
            AccountSignInRoute.choose(
                device: false, environment: ["SSH_CONNECTION": "10.0.0.2 52144 10.0.0.1 22"], onConsole: true)
                == .deviceCode)
        #expect(AccountSignInRoute.choose(device: false, environment: [:], onConsole: false) == .deviceCode)
        #expect(AccountSignInRoute.choose(device: false, environment: ["SSH_CONNECTION": ""], onConsole: true) == .app)
    }

    // The code's whole address would let a page someone else sent sign this Mac in.
    @Test func aCodeSignInShowsOnlyThePageAndTheCode() async throws {
        let account = FakeAccountService()
        let shown = Shown()
        let commands = Self.commands(account)
        let signingIn = Task {
            try await commands.signIn(
                .deviceCode, interrupt: AccountSignInInterrupt(account: account),
                openApp: { _ in Issue.record("The app opened.") }, show: shown.show)
        }
        try await eventually(every: .milliseconds(5)) { !account.deviceCodes.isEmpty }
        let flow = try #require(account.deviceCodes.first)
        account.settle(flow, as: .signedIn(FakeAccountService.signedIn))

        let overview = try await signingIn.value
        #expect(shown.all == ["Open https://account.example.com/device and enter BCDF-GHJK"])
        #expect(overview == AccountOverview(account: FakeAccountService.signedIn, entitlement: .pro()))
        #expect(account.calls == [.beginDeviceCode])
    }

    @Test func aCodeRefusedAtThePageFailsWithWhy() async throws {
        let account = FakeAccountService()
        let commands = Self.commands(account)
        let signingIn = Task {
            try await commands.signIn(
                .deviceCode, interrupt: AccountSignInInterrupt(account: account), openApp: { _ in }, show: { _ in })
        }
        try await eventually(every: .milliseconds(5)) { !account.deviceCodes.isEmpty }
        account.settle(try #require(account.deviceCodes.first), as: .failed(.denied))

        await #expect(throws: ServiceError.accountSignInFailed(.denied)) { _ = try await signingIn.value }
    }

    @Test func controlCEndsTheCodesFlowInOsmatesdAndExits130() async throws {
        let account = FakeAccountService()
        let interrupt = AccountSignInInterrupt(account: account)
        let commands = Self.commands(account)
        let signingIn = Task {
            try await commands.signIn(.deviceCode, interrupt: interrupt, openApp: { _ in }, show: { _ in })
        }
        try await eventually(every: .milliseconds(5)) { !account.deviceCodes.isEmpty }
        let flow = try #require(account.deviceCodes.first)
        interrupt.press()

        let failure = await failure { try await signingIn.value }
        guard case .interrupted(let explanation)? = failure else {
            Issue.record("\(String(describing: failure))")
            return
        }
        #expect(failure?.status == 130)
        #expect(explanation.code == "accountSignInFailed" && explanation.problem == "The sign-in was cancelled.")
        #expect(account.calls.contains(.cancelSignIn(flow)))
    }

    @Test func controlCBeforeOsmatesdGaveTheCodeEndsItsFlowOnceItDoes() async throws {
        let account = FakeAccountService()
        let interrupt = AccountSignInInterrupt(account: account)
        account.whileBeginningDeviceCode { interrupt.press() }
        let shown = Shown()

        let failure = await failure {
            try await Self.commands(account).signIn(
                .deviceCode, interrupt: interrupt, openApp: { _ in }, show: shown.show)
        }
        guard case .interrupted? = failure else {
            Issue.record("\(String(describing: failure))")
            return
        }
        let flow = try #require(account.deviceCodes.first)
        #expect(account.calls == [.beginDeviceCode, .cancelSignIn(flow)])
        #expect(shown.all.isEmpty)
    }

    // Pressed before either route starts, nothing begins: no code, and the app doesn't come to the front.
    @Test func controlCBeforeTheSignInStartsBeginsNothing() async throws {
        for route in [AccountSignInRoute.deviceCode, .app] {
            let account = FakeAccountService()
            let interrupt = AccountSignInInterrupt(account: account)
            interrupt.press()

            let failure = await failure {
                try await Self.commands(account).signIn(
                    route, interrupt: interrupt, openApp: { _ in Issue.record("The app opened.") }, show: { _ in })
            }
            guard case .interrupted(let explanation)? = failure else {
                Issue.record("\(route): \(String(describing: failure))")
                continue
            }
            #expect(failure?.status == 130, "\(route)")
            #expect(explanation.problem == "The sign-in was cancelled.", "\(route)")
            #expect(account.calls.isEmpty, "\(route)")
        }
    }

    // Once osmatesd drops the flow Control-C cancelled, its wait fails, and the command still exits 130.
    @Test func controlCExits130WhenOsmatesdDropsTheCancelledFlow() async throws {
        let account = FakeAccountService()
        account.forgetCancelledFlows()
        let interrupt = AccountSignInInterrupt(account: account)
        let commands = Self.commands(account)
        let signingIn = Task {
            try await commands.signIn(.deviceCode, interrupt: interrupt, openApp: { _ in }, show: { _ in })
        }
        try await eventually(every: .milliseconds(5)) { !account.deviceCodes.isEmpty }
        let flow = try #require(account.deviceCodes.first)
        interrupt.press()

        let failure = await failure { try await signingIn.value }
        guard case .interrupted? = failure else {
            Issue.record("\(String(describing: failure))")
            return
        }
        #expect(failure?.status == 130)
        #expect(account.calls.contains(.cancelSignIn(flow)))
    }

    // osmatesd's flow ended by itself, as after a restart, and no Control-C: the sign-in failed rather than stopped.
    @Test func aFlowCancelledElsewhereIsAFailure() async throws {
        let account = FakeAccountService()
        let commands = Self.commands(account)
        let signingIn = Task {
            try await commands.signIn(
                .deviceCode, interrupt: AccountSignInInterrupt(account: account), openApp: { _ in }, show: { _ in })
        }
        try await eventually(every: .milliseconds(5)) { !account.deviceCodes.isEmpty }
        await account.cancelSignIn(try #require(account.deviceCodes.first))

        await #expect(throws: ServiceError.accountSignInFailed(.cancelled)) { _ = try await signingIn.value }
    }

    @Test func atTheScreenTheAppSignsInWhileTheCommandWaits() async throws {
        let account = FakeAccountService()
        let shown = Shown()
        let commands = Self.commands(account)
        let signingIn = Task {
            try await commands.signIn(
                .app, interrupt: AccountSignInInterrupt(account: account), openApp: { shown.show($0.absoluteString) },
                show: shown.show)
        }
        try await eventually(every: .milliseconds(5)) { shown.all.count == 2 }
        // The app's sign-in, which osmatesd finishes for it.
        account.set(FakeAccountService.signedIn, entitlement: .pro())

        let overview = try await signingIn.value
        #expect(shown.all == ["osmates://account/sign-in", "Sign in on the page OSMates opened."])
        #expect(overview == AccountOverview(account: FakeAccountService.signedIn, entitlement: .pro()))
        #expect(account.calls.isEmpty)
    }

    // The command can't end the app's flow; the page stays for the person to finish or close.
    @Test func controlCStopsTheWaitForTheApp() async throws {
        let account = FakeAccountService()
        let interrupt = AccountSignInInterrupt(account: account)
        let shown = Shown()
        let commands = Self.commands(account)
        let signingIn = Task {
            try await commands.signIn(.app, interrupt: interrupt, openApp: { _ in }, show: shown.show)
        }
        try await eventually(every: .milliseconds(5)) { !shown.all.isEmpty }
        interrupt.press()

        let failure = await failure { try await signingIn.value }
        guard case .interrupted(let explanation)? = failure else {
            Issue.record("\(String(describing: failure))")
            return
        }
        #expect(explanation.problem == "Control-C stopped the wait for the sign-in.")
        #expect(account.calls.isEmpty)
    }

    @Test func theAppsSignInRunsOutAfterItsLimit() async throws {
        let account = FakeAccountService()

        await #expect(throws: ServiceError.accountSignInFailed(.expired)) {
            try await Self.commands(account).signIn(
                .app, interrupt: AccountSignInInterrupt(account: account), openApp: { _ in }, show: { _ in },
                appLimit: .milliseconds(50))
        }
    }

    @Test func anAppThatDoesntOpenOffersACode() async throws {
        struct Refused: LocalizedError {
            var errorDescription: String? { "The application can't be opened." }
        }
        let account = FakeAccountService()

        let failure = await failure {
            try await Self.commands(account).signIn(
                .app, interrupt: AccountSignInInterrupt(account: account), openApp: { _ in throw Refused() },
                show: { _ in })
        }
        let rendered = try CommandLineRecovery.render(#require(failure), json: false)
        #expect(
            rendered.lines == [
                "osmates: OSMates couldn't open its sign-in: The application can't be opened.",
                "To sign in with a code in any browser instead: osmates account sign-in --device",
            ])
        #expect(rendered.status == 1)
    }

    @Test func aMacSignedInStaysSignedIn() async throws {
        let account = FakeAccountService(status: FakeAccountService.signedIn, entitlement: .pro())
        let shown = Shown()

        let overview = try await Self.commands(account).signIn(
            .deviceCode, interrupt: AccountSignInInterrupt(account: account), openApp: { _ in }, show: shown.show)

        #expect(shown.all == ["This Mac is already signed in."])
        #expect(overview.account == FakeAccountService.signedIn)
        #expect(account.calls.isEmpty)
    }

    // A build without the official app's private package shows that it has no account and does nothing else.
    @Test func withoutThePackageOnlyTheStatusAnswers() async throws {
        let editions = FakeAccountService(entitlement: .beta)
        let commands = AccountCommandLine(account: UnavailableAccount(), edition: editions, now: { Self.now })

        #expect(try await commands.overview() == AccountOverview(account: .notInThisBuild, entitlement: .beta))
        await #expect(throws: ServiceError.accountUnavailable) {
            try await commands.signIn(
                .app, interrupt: AccountSignInInterrupt(account: UnavailableAccount()),
                openApp: { _ in Issue.record("The app opened.") }, show: { _ in })
        }
        await #expect(throws: ServiceError.accountUnavailable) { try await commands.signOut(removingThisMac: false) }
        await #expect(throws: ServiceError.accountUnavailable) { try await commands.machineID() }
        await #expect(throws: ServiceError.accountUnavailable) { try await commands.macs() }
        await #expect(throws: ServiceError.accountUnavailable) { try await commands.refresh() }
        // Before the file is read, so a missing one is no wrong input here.
        await #expect(throws: ServiceError.accountUnavailable) {
            try await commands.importFile(at: URL(filePath: "/nonexistent-\(UUID().uuidString)/activation.jwt"))
        }
    }

    // MARK: Sign-out

    // As Settings' option is off while the file holds this Mac's place: the same words, and the sign-out that keeps it.
    @Test func removingThisMacWhileItsFileHoldsIsRefusedWithTheSignOutThatKeepsIt() async throws {
        let account = FakeAccountService(status: Self.heldOffline, entitlement: .pro())

        let failure = try #require(await failure { try await Self.commands(account).signOut(removingThisMac: true) })
        #expect(
            CommandLineRecovery.render(failure, json: false).lines == [
                "osmates: Build Mac can't be removed from the account until 2027-12-01, when its activation file runs "
                    + "out.",
                "Remove it after that day.",
                "To sign out and leave this Mac on the account until then: osmates account sign-out",
            ])
        #expect(failure.status == 1)
        let error = CommandLineRecovery.error(for: failure).error
        #expect(error.code == "accountMacHeldOffline" && error.kind == .failed)
        #expect(
            error.actions == [
                CommandLineError.Action(
                    purpose: "sign out and leave this Mac on the account until then", destructive: false,
                    command: "osmates account sign-out")
            ])
        #expect(account.calls.isEmpty)

        let overview = try await Self.commands(account).signOut(removingThisMac: false)
        #expect(account.calls == [.signOut(removingThisMac: false)])
        #expect(overview.account.availability == .signedOut && overview.entitlement == .free(.account))
    }

    @Test func aFileThatRanOutHoldsNothing() async throws {
        var status = FakeAccountService.signedIn
        status.thisMac?.offlineUntil = Self.now
        let account = FakeAccountService(status: status, entitlement: .pro())

        _ = try await Self.commands(account).signOut(removingThisMac: true)

        #expect(account.calls == [.signOut(removingThisMac: true)])
        #expect(account.accountMacs == [FakeAccountService.otherMac])
    }

    // A Mac that holds no place has nothing to remove, as Settings' option is off then too.
    @Test func aMacWithoutAPlaceSignsOutOnly() async throws {
        var status = FakeAccountService.signedIn
        status.thisMac = nil
        let account = FakeAccountService(status: status, entitlement: .free(.account, lapse: .macLimit(holders: [])))

        _ = try await Self.commands(account).signOut(removingThisMac: true)

        #expect(account.calls == [.signOut(removingThisMac: false)])
    }

    @Test func signedOutThereIsNothingToSignOutOrRemove() async throws {
        let account = FakeAccountService()

        let overview = try await Self.commands(account).signOut(removingThisMac: false)
        #expect(overview == AccountOverview(account: FakeAccountService.signedOut, entitlement: .free(.account)))
        let removing = try #require(await failure { try await Self.commands(account).signOut(removingThisMac: true) })
        #expect(removing.explanation.code == "accountSignInRequired")
        #expect(removing.steps.map(\.command) == ["osmates account sign-in"])
        #expect(account.calls.isEmpty)
    }

    // osmatesd's refusal of a Mac signed out comes with the sign-in, which only the command line can name.
    @Test func osmatesdsRefusalSignedOutOffersTheSignIn() async throws {
        let account = FakeAccountService()
        let commands = Self.commands(account)

        for refused in [
            await failure { try await commands.macs() }, await failure { try await commands.refresh() },
            await failure { try await commands.removeMac("Studio") { _ in } },
        ] {
            let failure = try #require(refused)
            #expect(
                CommandLineRecovery.render(failure, json: false).lines == [
                    "osmates: This Mac isn't signed in to an account.",
                    "Sign in, then try again.",
                    "To see this Mac's edition and account: osmates account",
                    "To sign in: osmates account sign-in",
                ])
            #expect(failure.status == 1)
        }
        #expect(account.calls == [.macs, .refresh, .macs])
    }

    @Test func aRevokeThatFailsStillSignsOutAndSaysSo() async throws {
        let account = FakeAccountService(status: FakeAccountService.signedIn, entitlement: .pro())
        account.failRevokes()

        let overview = try await Self.commands(account).signOut(removingThisMac: false)

        #expect(overview.account.problem == .revokeFailed)
        #expect(
            AccountText.lines(overview, now: Self.now).contains(
                "OSMates couldn't tell the account service about the sign-out. This Mac forgot the sign-in anyway, "
                    + "and the service's copy runs out by itself."))
    }

    // MARK: Macs

    @Test func theMacsListThisMacFirstThenTheMostRecentlySeen() async throws {
        var old = FakeAccountService.otherMac
        old.id = try #require(AccountMacID("dev_01jbvh7pn9e3sv4bzq4rqk4m01"))
        old.name = "Old Mini"
        old.lastSeen = Date(timeIntervalSince1970: 1_700_000_000)
        let account = FakeAccountService(
            status: FakeAccountService.signedIn, macs: [old, FakeAccountService.otherMac, FakeAccountService.thisMac])

        let macs = try await Self.commands(account).macs()

        #expect(macs.map(\.name) == ["Build Mac", "Studio", "Old Mini"])
        #expect(
            AccountText.lines(macs, now: Self.now) == [
                "Build Mac  dev_01jbvh7pn9e3sv4bzq4rqk4kzh  This Mac.",
                "Studio  dev_01jbvh7pn9e3sv4bzq4rqk4m00  Last seen 2027-01-03.",
                "Old Mini  dev_01jbvh7pn9e3sv4bzq4rqk4m01  Last seen 2023-11-14.",
            ])
    }

    // Another Mac reports its own name, so the terminal gets it escaped.
    @Test func aMacsNameReachesTheTerminalEscaped() {
        var mac = FakeAccountService.otherMac
        mac.name = "Studio\u{1B}]52;c;aGk=\u{07}"
        mac.licensedSince = nil
        mac.offlineUntil = Self.fileRunsOut
        #expect(
            AccountText.lines([mac], now: Self.now) == [
                #"Studio\u{1b}]52;c;aGk=\u{7}  dev_01jbvh7pn9e3sv4bzq4rqk4m00  Last seen 2027-01-03. Holds none of "#
                    + "the account's places. Activated without internet until 2027-12-01."
            ])
    }

    @Test func removeMacFindsTheMacByItsIDOrItsName() async throws {
        for named in ["dev_01jbvh7pn9e3sv4bzq4rqk4m00", "Studio", "studio"] {
            let account = FakeAccountService(status: FakeAccountService.signedIn, entitlement: .pro())
            let shown = Shown()

            let overview = try await Self.commands(account).removeMac(named, show: shown.show)

            #expect(account.calls == [.macs, .removeMac(FakeAccountService.otherMac.id)], "\(named)")
            #expect(shown.all == ["Studio is off the account, and its place is free for another Mac."])
            #expect(account.accountMacs == [FakeAccountService.thisMac])
            #expect(overview.account == FakeAccountService.signedIn)
        }
    }

    @Test func aNameTwoMacsShareOrNoneHasIsWrongInput() async throws {
        var twin = FakeAccountService.otherMac
        twin.id = try #require(AccountMacID("dev_01jbvh7pn9e3sv4bzq4rqk4m01"))
        let account = FakeAccountService(
            status: FakeAccountService.signedIn, macs: [FakeAccountService.thisMac, FakeAccountService.otherMac, twin])

        let shared = try #require(await failure { try await Self.commands(account).removeMac("Studio") { _ in } })
        #expect(shared.status == 65)
        #expect(
            shared.explanation.problem.description
                == "2 of the account's Macs are named Studio. Give the ID of the one to remove: "
                + "dev_01jbvh7pn9e3sv4bzq4rqk4m00, dev_01jbvh7pn9e3sv4bzq4rqk4m01.")
        let missing = try #require(await failure { try await Self.commands(account).removeMac("Laptop") { _ in } })
        #expect(missing.status == 65)
        #expect(
            missing.explanation.problem
                == "The account has no Mac named Laptop. Its Macs: Build Mac, Studio, Studio.")
        #expect(account.calls == [.macs, .macs])
    }

    // As Settings does, removing this Mac is its sign-out, with the same refusal while its file holds.
    @Test func removingThisMacSignsItOut() async throws {
        let account = FakeAccountService(status: FakeAccountService.signedIn, entitlement: .pro())
        let shown = Shown()

        let overview = try await Self.commands(account).removeMac("Build Mac", show: shown.show)

        #expect(account.calls == [.macs, .signOut(removingThisMac: true)])
        #expect(shown.all == ["This Mac signed out, and its place on the account is free."])
        #expect(overview.account.availability == .signedOut)

        let held = FakeAccountService(
            status: Self.heldOffline, entitlement: .pro(), macs: [Self.heldOffline.thisMac].compactMap(\.self))
        let failure = try #require(await failure { try await Self.commands(held).removeMac("Build Mac") { _ in } })
        #expect(failure.explanation.code == "accountMacHeldOffline")
        #expect(failure.steps.map(\.command) == ["osmates account sign-out"])
    }

    // Another Mac reports its own name, so the refusal's name reaches the terminal escaped.
    @Test func aHeldMacsNameInTheRefusalIsEscaped() async throws {
        var held = FakeAccountService.otherMac
        held.name = "Studio\u{1B}]52;c;aGk=\u{07}"
        held.offlineUntil = Self.fileRunsOut
        let account = FakeAccountService(
            status: FakeAccountService.signedIn, macs: [FakeAccountService.thisMac, held])

        let refusal = await #expect(throws: ServiceError.self) {
            try await Self.commands(account).removeMac(held.id.rawValue) { _ in }
        }
        let rendered = CommandLineRecovery.render(.explained(try #require(refusal).explanation), json: false)
        #expect(
            rendered.lines.first
                == #"osmates: Studio\u{1b}]52;c;aGk=\u{7} can't be removed from the account until 2027-12-01, when "#
                + "its activation file runs out.")
        #expect(!rendered.lines.joined().contains("\u{1B}"))
    }

    @Test func anotherMacWhoseFileHoldsStays() async throws {
        var held = FakeAccountService.otherMac
        held.offlineUntil = Self.fileRunsOut
        let account = FakeAccountService(
            status: FakeAccountService.signedIn, macs: [FakeAccountService.thisMac, held])

        await #expect(throws: ServiceError.accountMacHeldOffline(name: "Studio", until: Self.fileRunsOut)) {
            try await Self.commands(account).removeMac("Studio") { _ in }
        }
        #expect(account.calls == [.macs])
    }

    // This Mac takes the place just freed at once, rather than at osmatesd's next daily check.
    @Test func aMacWithoutAPlaceTakesTheOneFreed() async throws {
        var placeless = FakeAccountService.signedIn
        placeless.thisMac = nil
        placeless.macsInUse = 3
        let account = FakeAccountService(
            status: placeless, entitlement: .free(.account, lapse: .macLimit(holders: ["Build Mac", "Studio"])))
        account.refreshes(to: FakeAccountService.signedIn, entitlement: .pro())

        let overview = try await Self.commands(account).removeMac("Studio") { _ in }

        #expect(account.calls == [.macs, .removeMac(FakeAccountService.otherMac.id), .refresh])
        #expect(overview == AccountOverview(account: FakeAccountService.signedIn, entitlement: .pro()))
    }

    @Test func aRemovalStandsWhenTheAccountCantBeAskedAgain() async throws {
        var placeless = FakeAccountService.signedIn
        placeless.thisMac = nil
        let account = FakeAccountService(status: placeless, entitlement: .free(.account))
        account.fail(.refresh, with: ServiceError.accountUnreachable)

        let overview = try await Self.commands(account).removeMac("Studio") { _ in }

        #expect(account.calls == [.macs, .removeMac(FakeAccountService.otherMac.id), .refresh])
        #expect(overview.account == placeless)
    }

    // MARK: Refresh, machine ID and import

    @Test func refreshAsksTheAccountNow() async throws {
        let account = FakeAccountService(status: FakeAccountService.signedIn, entitlement: .free(.account))
        account.refreshes(to: FakeAccountService.signedIn, entitlement: Self.pro)

        let overview = try await Self.commands(account).refresh()

        #expect(overview == AccountOverview(account: FakeAccountService.signedIn, entitlement: Self.pro))
        #expect(account.calls == [.refresh])
    }

    @Test func theMachineIDIsOsmatesdsSignedInOrNot() async throws {
        #expect(
            try await Self.commands(FakeAccountService()).machineID()
                == AccountMachineID(machineID: FakeHostIdentity.sampleID))
        var unread = FakeAccountService.signedOut
        unread.machineID = nil
        let failure = try #require(
            await failure { try await Self.commands(FakeAccountService(status: unread)).machineID() })
        #expect(failure.explanation.problem == "osmatesd couldn't read this Mac's machine ID.")
    }

    @Test func importSendsTheFileAndShowsWhatItGave() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "account-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Build Mac.jwt")
        let token = Data(repeating: UInt8(ascii: "a"), count: AccountFile.maximumSize)
        try token.write(to: file)
        let account = FakeAccountService()

        let overview = try await Self.commands(account).importFile(at: file)

        #expect(account.calls == [.importFile(token)])
        #expect(overview == AccountOverview(account: FakeAccountService.signedIn, entitlement: .pro()))
    }

    // Refused unread past the size the official client takes, as Settings refuses it; a missing file is wrong input.
    @Test func aFileTooLargeOrMissingIsRefused() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "account-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let large = folder.appending(path: "large.jwt")
        try Data(count: AccountFile.maximumSize + 1).write(to: large)

        #expect(throws: ServiceError.accountFileRefused(.notOSMates)) { try AccountCommandLine.contents(of: large) }
        let missing = #expect(throws: CommandLineFailure.self) {
            try AccountCommandLine.contents(of: folder.appending(path: "missing.jwt"))
        }
        #expect(missing?.status == 65)
    }

    // MARK: Words

    @Test func signedInItShowsTheAccountThisMacAndWhatToRunNext() {
        var status = FakeAccountService.signedIn
        status.teams = ["Acme", "Build\u{1B}[2J", "Core"]
        #expect(
            AccountText.lines(AccountOverview(account: status, entitlement: Self.pro), now: Self.now) == [
                "This Mac runs OSMates Pro.",
                #"Signed in as ada@example.com, with seats in Acme, Build\u{1b}[2J and Core."#,
                "This Mac: Build Mac. 2 of 3 Macs in use.",
                "Last confirmed: 2027-01-15",
                "Machines at once: any number",
                "Pro features: More than two machines at once",
                "Team features: none",
                "Pro on releases through: 2027-12-01",
                "Account confirmed through: 2027-12-01",
                "To list the account's Macs: osmates account macs",
                "To manage your TablePro Account: https://account.example.com/",
                "To sign out: osmates account sign-out",
            ])
        status.teams = ["Acme"]
        status.thisMac = nil
        status.lastConfirmed = nil
        #expect(
            AccountText.lines(AccountOverview(account: status, entitlement: Self.pro), now: Self.now)[1...3] == [
                "Signed in as ada@example.com, with a seat in Acme.",
                "This Mac holds none of the account's places. 2 of 3 Macs in use.",
                "Last confirmed: not yet",
            ])
        #expect(
            AccountText.lines(AccountOverview(account: Self.heldOffline, entitlement: Self.pro), now: Self.now)[2]
                == "This Mac: Build Mac. 2 of 3 Macs in use. Activated without internet until 2027-12-01.")
    }

    // A renewal paid after the year ended names the releases it leaves Free; the JSON carries each year.
    @Test func aLateRenewalNamesTheReleasesThatRunFree() throws {
        var pro = Self.pro
        let ended = Date(timeIntervalSince1970: 1_796_083_200)
        let renewed = Date(timeIntervalSince1970: 1_798_675_200)
        pro.updateWindows = [
            UpdateWindow(from: ended.addingTimeInterval(-365 * 86_400), until: ended),
            UpdateWindow(from: renewed, until: Self.fileRunsOut),
        ]
        let lines = AccountText.lines(
            AccountOverview(account: FakeAccountService.signedIn, entitlement: pro), now: Self.now)
        let through = try #require(lines.firstIndex(of: "Pro on releases through: 2027-12-01"))
        #expect(lines[through + 1] == "Free on releases between: 2026-12-01 and 2026-12-31 (renewed late)")
        let overview = AccountOverview(account: FakeAccountService.signedIn, entitlement: pro)
        try Self.check(overview, "show")
        let free = Entitlement.free(.account, lapse: .releaseBetweenUpdates(ended: ended, renewed: renewed))
        try Self.check(AccountOverview(account: FakeAccountService.signedIn, entitlement: free), "show")
    }

    // Pro bought before 1.0 has no year yet: the line names the release that starts it, and the JSON carries it.
    @Test func proWhoseYearWaitsNamesTheReleaseThatStartsIt() throws {
        var pro = Self.pro
        pro.updateWindows = nil
        pro.updatesFrom = "1.0.0"
        let overview = AccountOverview(account: FakeAccountService.signedIn, entitlement: pro)
        let lines = AccountText.lines(overview, now: Self.now)
        let year = try #require(lines.firstIndex(of: "Pro updates: a year from OSMates 1.0"))
        #expect(lines[year + 1] == "Account confirmed through: 2027-12-01")
        #expect(!lines.contains { $0.hasPrefix("Pro on releases through") })
        let object = try JSONSerialization.jsonObject(with: CommandLineJSON.document(overview))
        #expect(((object as? [String: Any])?["entitlement"] as? [String: Any])?["updatesFrom"] as? String == "1.0.0")
        try Self.check(overview, "show")
    }

    @Test func signedOutItShowsTheMachineIDAndBothWaysIn() {
        #expect(
            AccountText.lines(
                AccountOverview(account: FakeAccountService.signedOut, entitlement: .free(.account)), now: Self.now)
                == [
                    "This Mac runs OSMates Free.",
                    "Not signed in.",
                    "Machine ID: \(FakeHostIdentity.sampleID)",
                    "Machines at once: 2",
                    "Pro features: none",
                    "Team features: none",
                    "To sign in: osmates account sign-in",
                    "To use an activation file made for this machine ID on your TablePro Account at "
                        + "account.example.com: osmates account import <file>",
                ])
        #expect(
            AccountText.lines(
                AccountOverview(account: FakeAccountService.signedOut, entitlement: Self.pro), now: Self.now)[1]
                == "Not signed in. Activated without internet until 2027-12-01.")
    }

    // The account's host is the one the private package's endpoints give, never one these words carry.
    @Test func theActivationLineNamesTheAccountsHostWhenTheStatusHasIt() throws {
        var status = FakeAccountService.signedOut
        status.manageURL = try #require(URL(string: "https://account.example.com:8443/"))
        #expect(
            AccountText.lines(AccountOverview(account: status, entitlement: .free(.account)), now: Self.now).last
                == "To use an activation file made for this machine ID on your TablePro Account at "
                + "account.example.com:8443: osmates account import <file>")
        status.manageURL = nil
        #expect(
            AccountText.lines(AccountOverview(account: status, entitlement: .free(.account)), now: Self.now).last
                == "To use an activation file made for this machine ID on your TablePro Account: "
                + "osmates account import <file>")
    }

    // A problem the standing already says isn't said twice.
    @Test func aProblemIsOneLineWithHowLongThePlanHolds() {
        var status = FakeAccountService.signedIn
        status.problem = .unreachable(since: Date(timeIntervalSince1970: 1_799_500_000))
        let lines = AccountText.lines(AccountOverview(account: status, entitlement: Self.pro), now: Self.now)
        #expect(
            lines.contains(
                "OSMates hasn't reached the account service since 2027-01-09. This Mac keeps its plan until 2027-12-01."
            ))
        let lapsed = Entitlement.free(.account, lapse: .unconfirmed(since: Self.fileRunsOut))
        #expect(
            !AccountText.lines(AccountOverview(account: status, entitlement: lapsed), now: Self.now).contains {
                $0.hasPrefix("OSMates hasn't reached")
            })
        status.problem = .keychainUnavailable
        #expect(
            AccountText.lines(AccountOverview(account: status, entitlement: Self.pro), now: Self.now).contains(
                "The login keychain is locked, or won't give OSMates this Mac's sign-in without asking, so the "
                    + "account can't be checked. Log in at this Mac once, or use an activation file."))
    }

    // MARK: Failures

    // Each account error exits as its kind and offers the commands of its actions, and the sign-in where it's missing.
    @Test func everyAccountErrorExitsAsItsKind() throws {
        let cases: [(error: ServiceError, status: Int32, steps: [String])] = [
            (.accountUnavailable, 1, ["To see what OSMates Pro and Team add: https://osmates.com/pricing"]),
            (.accountSignInFailed(.denied), 1, []),
            (.accountSignInFailed(.unreachable), 75, []),
            (.accountUnreachable, 75, []),
            (.accountKeychainUnavailable, 75, []),
            (.accountMacLimit(["Studio"]), 1, ["To see this Mac's edition and account: osmates account"]),
            (.accountMacHeldOffline(name: "Studio", until: Self.fileRunsOut), 1, []),
            (
                .accountSignInRequired, 1,
                ["To see this Mac's edition and account: osmates account", "To sign in: osmates account sign-in"]
            ),
            (.accountFileRefused(.otherMac), 65, ["To see this Mac's edition and account: osmates account"]),
            (.accountFileRefused(.damaged), 65, []),
        ]
        #expect(
            Set(cases.map(\.error.encodedCase))
                == Set(ServiceError.EncodedCase.allCases.filter { $0.rawValue.hasPrefix("account") }))
        for (error, status, steps) in cases {
            let rendered = CommandLineRecovery.render(AccountCommandLine.failure(for: error), json: false)
            #expect(rendered.status == status, "\(error)")
            #expect(rendered.lines.first == "osmates: \(error.explanation.problem)", "\(error)")
            #expect(rendered.lines.filter { $0.hasPrefix("To ") } == steps, "\(error)")
            let line = try #require(
                CommandLineRecovery.render(AccountCommandLine.failure(for: error), json: true).lines.first)
            let object = try JSONDecoder().decode(CommandLineError.self, from: Data(line.utf8))
            #expect(object.error.code == error.encodedCase.rawValue, "\(error)")
        }
    }

    // Every command the account's lines and steps name is one the command line takes, as docs/reference has it.
    @Test func everyCommandNamedIsOneTheCommandLineTakes() async throws {
        struct Refused: Error {}
        let vocabulary = try ReferenceVocabulary(repository: Self.repository)
        let held = FakeAccountService(status: Self.heldOffline, entitlement: .pro())
        let refusal = await failure { try await Self.commands(held).signOut(removingThisMac: true) }
        let unopened = await failure {
            try await Self.commands(FakeAccountService()).signIn(
                .app, interrupt: AccountSignInInterrupt(account: held), openApp: { _ in throw Refused() },
                show: { _ in })
        }
        let failures = [refusal, unopened, AccountCommandLine.failure(for: .accountSignInRequired)].compactMap(\.self)
        let lines =
            AccountText.lines(AccountOverview(account: FakeAccountService.signedIn, entitlement: Self.pro))
            + AccountText.lines(AccountOverview(account: FakeAccountService.signedOut, entitlement: .free(.account)))
        let commands =
            lines.compactMap { line in line.range(of: ": osmates ").map { "osmates " + line[$0.upperBound...] } }
            + failures.flatMap(\.steps).map(\.command)
            + [CommandLineRecovery.command(for: .accountSettings)].compactMap(\.self)
        #expect(commands.count == 8)
        for command in commands {
            let words = command.split(separator: " ").dropFirst().map(String.init)
            let named = words.filter { !$0.hasPrefix("-") && !$0.hasPrefix("<") }
            let path = vocabulary.command(of: words)
            #expect(Array(path.prefix(named.count)) == named, "\(command)")
            #expect(vocabulary.jsonCommands[path] != nil, "\(command)")
            for option in words where option.hasPrefix("--") {
                #expect(vocabulary.longOptions.contains(option), "\(command)")
            }
        }
    }

    // MARK: Schemas

    // The bytes each command prints, against its schema under docs/reference/schemas/0/cli/account.
    static func check<Output: Codable>(_ output: Output, _ command: String) throws {
        let printed = try CommandLineJSON.document(output)
        let file = repository.appending(path: "docs/reference/schemas/0/cli/account/\(command).json")
        for validator in [
            try SchemaValidator(try TypeSchema.document(for: Output.self, context: .commandLine)),
            try SchemaValidator(file: file),
        ] {
            let violations = try validator.violations(of: printed, mode: .strict)
            #expect(violations.isEmpty, "account \(command): \(violations)")
        }
    }

    @Test func everyOutputMeetsItsCommandsSchema() throws {
        var problem = Self.heldOffline
        problem.teams = ["Acme"]
        problem.problem = .unreachable(since: Self.now)
        let overviews = [
            AccountOverview(account: FakeAccountService.signedIn, entitlement: .pro()),
            AccountOverview(account: FakeAccountService.signedOut, entitlement: .free(.account)),
            AccountOverview(account: .notInThisBuild, entitlement: .beta),
            AccountOverview(
                account: problem, entitlement: .free(.account, lapse: .macLimit(holders: ["Studio", "Mini"]))),
            AccountOverview(account: problem, entitlement: .free(.account, lapse: .removedFromAccount(on: Self.now))),
        ]
        for command in ["show", "sign-in", "sign-out", "refresh", "import", "remove-mac"] {
            for overview in overviews {
                try Self.check(overview, command)
            }
        }
        try Self.check([FakeAccountService.thisMac, FakeAccountService.otherMac], "macs")
        try Self.check([AccountMac](), "macs")
        try Self.check(AccountMachineID(machineID: FakeHostIdentity.sampleID), "machine-id")
    }
}
