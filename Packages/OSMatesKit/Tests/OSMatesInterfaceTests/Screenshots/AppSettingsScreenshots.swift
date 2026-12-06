import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

@testable import OSMatesInterface

// Each pane's states at the pane's width in the window, as tall as its form, and each sheet at its ideal and smallest
// widths; the window is SettingsWindowScreenshots'. Dialogs and the browser page do not draw here.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct AppSettingsScreenshots {
    let screenshots = Screenshots()

    // ADR-0232: the library's states, each with its buttons, under the Status row.
    @Test func general() async throws {
        for (state, status, failure) in [
            ("running", LaunchAgentStatus.enabled, nil), ("off", .notRegistered, nil),
            ("requires-approval", .requiresApproval, nil),
            ("did-not-start", .notRegistered, LaunchAgentError.failed("The operation couldn’t be completed.")),
            ("missing", .notRegistered, .missingFromApp),
        ] {
            let fixture = try await SettingsFixtures(service: status)
            if let failure {
                await fixture.failRegistration(failure)
            }
            try await shoot(fixture.general(), "settings-general", state)
        }
        let silent = try await SettingsFixtures(answers: false)
        try await shoot(silent.general(), "settings-general", "not-responding")
        let fixture = try await SettingsFixtures()
        try await shoot(fixture.general(showsDetails: true), "settings-general", "details")
        try await shoot(fixture.general(notificationsAreOff: true), "settings-general", "notifications-off")
    }

    @Test func storage() async throws {
        try await shoot(try await SettingsFixtures().storage(), "settings-storage", "image-cache-attached")
        let away = try await SettingsFixtures(imageCacheAttached: false)
        try await shoot(away.storage(), "settings-storage", "image-cache-away")
    }

    @Test func commandLine() async throws {
        let states: [(String, SettingsFixtures.CommandLine, Bool, [String])] = [
            ("off", .off, false, []), ("on", .on, true, []), ("homebrew", .homebrew, false, []),
            ("by-hand", .byHand, false, []), ("read-only-file", .readOnlyFile, false, []),
            ("ssh-reached-with-osmates", .off, true, ["fedora*"]),
        ]
        for (state, commandLine, ssh, patterns) in states {
            let fixture = try await SettingsFixtures(commandLine: commandLine, ssh: ssh, patterns: patterns)
            await fixture.commandLineModel.refresh()
            if commandLine == .readOnlyFile {
                await fixture.commandLineModel.setPathOn(true)
            }
            try await shoot(fixture.commandLineView(), "settings-command-line", state)
        }
    }

    // Include beta versions is always there, on by default in a beta build (ADR-0216).
    @Test func updates() async throws {
        let stable = SettingsFixtures.Updates(channel: nil)
        try await shoot(stable.view(), "settings-updates", "stable")
        let beta = SettingsFixtures.Updates(channel: "beta")
        try await shoot(beta.view(), "settings-updates", "beta")
        let unavailable = SettingsFixtures.Updates(channel: nil, sparkle: false)
        try await shoot(unavailable.view(), "settings-updates", "unavailable")
    }

    // A build without the private package, which signs nothing in (ADR-0164 point 18).
    @Test func account() async throws {
        for (state, entitlement) in [("free-from-source", Entitlement.free(.builtFromSource)), ("beta", .beta)] {
            let account = AccountModel(source: FakeEditionSource(entitlement))
            await account.refresh()
            try await shoot(Self.account(account), "settings-account", state)
        }
        let failing = FakeEditionSource()
        failing.fail(with: ServiceError.serviceUnreachable("The connection to OSMates' background service was lost."))
        let unavailable = AccountModel(source: failing)
        await unavailable.refresh()
        try await shoot(Self.account(unavailable), "settings-account", "unavailable")
    }

    // The official app's account: signed out, signed in to Pro or Team, each lapse and each problem of the status.
    @Test func accountSignedInAndOut() async throws {
        for (state, status, entitlement) in AccountFixtures.states {
            let account = await AccountFixtures.model(status, entitlement)
            try await shoot(Self.account(account), "settings-account", state)
        }
    }

    // Sign In… while osmatesd's page is open in the browser's sheet, which draws only in the app.
    @Test func accountSigningIn() async throws {
        let account = await AccountFixtures.model(FakeAccountService.signedOut, .free(.account))
        let signIn = Task { await account.signIn() }
        for _ in 0..<500 where !account.isSigningIn {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(account.isSigningIn)
        try await shoot(Self.account(account), "settings-account", "signing-in")
        account.cancelSignIn()
        await signIn.value
    }

    @Test func accountMacs() async throws {
        let listed = await AccountFixtures.model(FakeAccountService.signedIn, .pro(), macs: AccountFixtures.macs)
        await listed.readMacs()
        try await shootSheet(
            AccountMacsSheet().environment(listed), "account-macs-sheet", "list", ideal: AccountMacsSheet.idealWidth,
            smallest: AccountMacsSheet.minimumWidth)

        let service = FakeAccountService(status: FakeAccountService.signedIn, entitlement: .pro())
        service.fail(.macs, with: ServiceError.accountUnreachable)
        let failed = AccountModel(source: service, account: service, web: FakeWebAuthentication(.open))
        await failed.refresh()
        await failed.readMacs()
        try #require(failed.macsProblem != nil)
        try await shootSheet(
            AccountMacsSheet().environment(failed), "account-macs-sheet", "failed",
            ideal: AccountMacsSheet.idealWidth, smallest: AccountMacsSheet.minimumWidth)
    }

    // The team OrganizationTeam names: before sign-in, waiting, reporting and refused, and Show Report (ADR-0239).
    @Test func accountTeamReport() async throws {
        for (state, status, view) in AccountFixtures.teamStates {
            let account = await AccountFixtures.model(status, .pro(), team: view)
            try await shoot(Self.account(account), "settings-account", state)
        }
        let sent = try #require(AccountFixtures.teamStates.first { $0.0 == "team-active" })
        let account = await AccountFixtures.model(sent.1, .pro(), team: sent.2)
        try await shootSheet(
            TeamReportSheet().environment(account), "team-report-sheet", "sent", ideal: TeamReportSheet.idealWidth,
            smallest: TeamReportSheet.minimumWidth)
    }

    @Test func activateWithoutInternet() async throws {
        let account = await AccountFixtures.model(FakeAccountService.signedOut, .free(.account))
        try await shootSheet(
            ActivateWithoutInternetSheet().environment(account), "activate-without-internet-sheet", "machine-id",
            ideal: ActivateWithoutInternetSheet.idealWidth, smallest: ActivateWithoutInternetSheet.minimumWidth)
    }

    // Also remove this Mac, and the same sheet while this Mac's activation file holds its place.
    @Test func accountSignOut() async throws {
        let removable = await AccountFixtures.model(FakeAccountService.signedIn, .pro())
        try await shootSheet(
            AccountSignOutSheet().environment(removable), "account-sign-out-sheet", "remove-offered",
            ideal: AccountSignOutSheet.idealWidth, smallest: AccountSignOutSheet.minimumWidth)
        let held = await AccountFixtures.model(AccountFixtures.heldOffline, .pro(validThrough: AccountFixtures.held))
        try await shootSheet(
            AccountSignOutSheet().environment(held), "account-sign-out-sheet", "held-offline",
            ideal: AccountSignOutSheet.idealWidth, smallest: AccountSignOutSheet.minimumWidth)
    }

    static func account(_ model: AccountModel) -> some View {
        AccountSettingsView(licenseAgreement: URL(string: "https://osmates.com/terms") ?? URL(filePath: "/"))
            .environment(model)
    }

    // A Pro Mac whose year of updates ended before the newest release: Sparkle offers it only through Install Anyway.
    @Test func updatesPastTheYear() async throws {
        try await shoot(try await SettingsFixtures.Updates.pastTheYear(), "settings-updates", "past-the-year")
    }

    // A renewal paid 60 days after the year ended: the newest release, dated in between, runs Free renewed or not.
    @Test func updatesBetweenALateRenewal() async throws {
        let end = Date(timeIntervalSince1970: 1_800_000_000)
        let renewed = end.addingTimeInterval(60 * 86_400)
        let windows = [
            UpdateWindow(from: end.addingTimeInterval(-365 * 86_400), until: end),
            UpdateWindow(from: renewed, until: renewed.addingTimeInterval(365 * 86_400)),
        ]
        let updates = SettingsFixtures.Updates(channel: nil)
        let account = AccountModel(source: FakeEditionSource(.pro(updateWindows: windows)), updater: updates.updater)
        await account.refresh()
        _ = updates.updater.mayCheck(inBackground: true)
        _ = updates.updater.offer(
            [end.addingTimeInterval(40 * 86_400)], running: "1.2.0", build: { _ in "1.3.0" }, released: { $0 },
            version: { _ in "1.3.0" })
        updates.updater.checkEnded()
        try #require(updates.updater.uncovered != nil)
        try await shoot(updates.view().environment(account), "settings-updates", "between-renewals")
    }

    @Test func privacy() async throws {
        let off = try SettingsFixtures.Privacy()
        await off.model.reload()
        try await shoot(off.view(), "settings-privacy", "off")

        let waiting = try SettingsFixtures.Privacy(on: true, waiting: .notTaken)
        await waiting.model.reload()
        try await shoot(waiting.view(), "settings-privacy", "waiting")

        let unavailable = try SettingsFixtures.Privacy(available: false)
        await unavailable.model.reload()
        try await shoot(unavailable.view(), "settings-privacy", "unavailable")

        let managed = try SettingsFixtures.Privacy(on: true, managed: true)
        await managed.model.reload()
        try await shoot(managed.view(), "settings-privacy", "managed")
    }

    @Test func reports() async throws {
        let listed = try SettingsFixtures.Privacy(reports: true)
        await listed.model.reload()
        let first = try #require(listed.model.waitingRows.first?.id)
        try await shootSheet(listed.sheet(selecting: first), "list")
        try await shootSheet(listed.sheet(), "no-selection")

        let empty = try SettingsFixtures.Privacy()
        await empty.model.reload()
        try await shootSheet(empty.sheet(), "empty")

        let failed = try SettingsFixtures.Privacy(reports: true)
        failed.outbox.readFailure = CocoaError(.fileReadNoPermission)
        await failed.model.reload()
        try #require(failed.model.listingFailure != nil)
        try await shootSheet(failed.sheet(), "failed")
    }

    private func shoot(_ view: some View, _ surface: String, _ state: String) async throws {
        let width = SettingsWindowSize.pane
        let height = NSHostingView(rootView: view.frame(width: width)).fittingSize.height
        let size = CGSize(width: width, height: max(height, 200))
        try expectDrawn(await screenshots.shoot(view, surface: surface, state: state, size: size))
    }

    // A List fills its rows on later turns, which LibraryShots waits for.
    private func shootSheet(_ view: some View, _ state: String) async throws {
        let shots = LibraryShots(screenshots: screenshots, surface: "reports-sheet")
        try await shots.expect(view, state, size: ReportsSheet.idealSize)
        try await shots.expect(view, state, small: true, size: ReportsSheet.minimumSize)
    }

    // A sheet at its ideal and smallest widths, as tall as it asks to be.
    private func shootSheet(
        _ view: some View, _ surface: String, _ state: String, ideal: CGFloat, smallest: CGFloat
    ) async throws {
        for (width, small) in [(ideal, false), (smallest, true)] {
            let height = NSHostingView(rootView: view.frame(width: width)).fittingSize.height
            let size = CGSize(width: width, height: min(max(height, 240), 900))
            let shots = LibraryShots(screenshots: screenshots, surface: surface)
            try await shots.expect(view, state, small: small, size: size)
        }
    }

    private func expectDrawn(_ shots: [Screenshots.Shot]) throws {
        try #require(shots.count == Screenshots.Appearance.allCases.count)
        for shot in shots {
            #expect(!shot.windowWasShown, "\(shot.name)")
            #expect(shot.png.count > 1_000, "\(shot.name)")
            #expect(shot.file == nil || screenshots.folder != nil)
        }
    }
}
