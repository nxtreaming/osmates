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
            [end.addingTimeInterval(40 * 86_400)], released: { $0 }, version: { _ in "1.3.0" }, isNewer: { $0 > $1 })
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

// Synthetic accounts, machines and paths keep personal data out of screenshots.
@MainActor
struct SettingsFixtures {
    enum CommandLine: Equatable {
        case off, on, homebrew, byHand, readOnlyFile
    }

    static let gib: UInt64 = 1 << 30

    let control: FakeLaunchAgentControl
    let registration: ServiceRegistration
    let library: LibraryModel
    let commandLineModel: CommandLineModel

    // `answers` false: osmatesd is on and doesn't answer the library.
    init(
        service: LaunchAgentStatus = .enabled, answers: Bool = true, commandLine: CommandLine = .off, ssh: Bool = false,
        patterns: [String] = [], imageCacheAttached: Bool = true
    ) async throws {
        control = FakeLaunchAgentControl(status: service)
        registration = ServiceRegistration(
            control: control, loginJob: FakeLaunchAgentControl(status: service),
            remoteHelper: FakeLaunchAgentControl(), isOnReadOnlyVolume: false, build: "build-1", openLoginItems: {},
            whenRegistered: {}, registerRetry: (.milliseconds(1), .milliseconds(1)))
        let store = FakeMachineStore()
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(),
            library: .fake(
                store: store, defaultUser: "alex", personSSH: FakePersonSSHConfiguration(patterns), macName: "studio",
                imageCache: ScreenshotImageCache.location(attached: imageCacheAttached)),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 412,
            version: "0.9.0")
        for name in ["debian", "fedora"] {
            _ = try await supervisor.createMachine(
                MachineRequest(
                    name: name, image: "debian-13", cpuCount: 2, memorySize: 4 * Self.gib, diskSize: 32 * Self.gib))
        }
        let (reconnections, _) = AsyncStream.makeStream(of: Void.self)
        let traced = TracedService(supervisor)
        if !answers {
            traced.statusScript = .fails(.serviceUnreachable("The connection to OSMates' background service was lost."))
        }
        library = LibraryModel(
            service: traced,
            jobs: JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem()),
            reconnections: reconnections, ssh: Self.ssh(installed: ssh))
        if service == .enabled {
            _ = await library.load()
        }
        commandLineModel = CommandLineModel(setup: Self.commandLine(commandLine), situation: { .current })
    }

    func general(notificationsAreOff: Bool = false, showsDetails: Bool = false) -> some View {
        GeneralSettingsView(notificationsAreOff: notificationsAreOff, showsDetails: showsDetails)
            .environment(registration)
            .environment(library)
    }

    // A Turn On or Try Again that macOS refused.
    func failRegistration(_ failure: LaunchAgentError) async {
        control.answer(failure)
        await registration.register()
    }

    func storage() -> some View {
        StorageSettingsView()
            .environment(library)
    }

    func commandLineView() -> some View {
        CommandLineSettingsView()
            .environment(library)
            .environment(commandLineModel)
    }

    static func ssh(installed: Bool) -> SSHSetup {
        SSHSetup(
            backup: "~/.ssh/config.osmates-backup", command: "'/Applications/OSMates.app/Contents/Helpers/osmates'",
            includeStatus: { installed ? .installed : .notInstalled }, install: {}, uninstall: {},
            openTerminal: { _ in }, openVSCode: { _, _ in }, vsCodeAvailable: { false },
            macNetworks: { SSHSetup.Networks(subnets: [], addresses: []) })
    }

    static func commandLine(_ shape: CommandLine) -> CommandLineSetup {
        let link = CommandLineLink(path: "/opt/homebrew/bin/osmates", target: "/Applications/OSMates.app")
        let state: CommandLineState =
            switch shape {
            case .off, .readOnlyFile: CommandLineState(personal: .none)
            case .on: CommandLineState(personal: .thisApp, pathLines: .on)
            case .homebrew: CommandLineState(personal: .none, homebrew: link)
            case .byHand:
                CommandLineState(
                    personal: .none,
                    byHand: CommandLineLink(path: "/usr/local/bin/osmates", target: "/Applications/OSMates.app"))
            }
        return CommandLineSetup(
            personalLink: "~/.local/bin/osmates", folder: "~/.local/bin", display: { $0 }, state: { _ in state },
            shell: {
                shape == .readOnlyFile
                    ? CommandLineSetup.Shell(kind: .appends(file: "~/.zprofile", backup: "~/.zprofile.osmates-backup"))
                    : CommandLineSetup.Shell(kind: .makes(file: "~/.zprofile"))
            },
            link: {}, unlink: {},
            addPath: {
                if shape == .readOnlyFile {
                    throw CommandLineSetup.ReadOnlyFile(
                        file: "~/.zprofile",
                        lines:
                            "# OSMates: Settings > Command Line removes these two lines.\n"
                            + #"case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) export PATH="$PATH:$HOME/.local/bin" ;; esac"#
                    )
                }
            },
            removePath: {}, repair: nil)
    }

    @MainActor
    struct Updates {
        let updater: SoftwareUpdater

        init(channel: String?, sparkle: Bool = true) {
            let fake = FakeSparkleUpdater()
            fake.automaticallyChecksForUpdates = true
            fake.allowsAutomaticUpdates = true
            fake.lastUpdateCheckDate = Date(timeIntervalSince1970: 1_793_700_000)
            updater = SoftwareUpdater(
                sparkle: sparkle ? fake : nil, channel: channel,
                suite: "com.osmates.tests.screenshots.\(UUID().uuidString)")
            updater.start()
        }

        func view() -> some View {
            UpdatesSettingsView()
                .environment(updater)
        }

        static func pastTheYear() async throws -> some View {
            let end = Date(timeIntervalSince1970: 1_800_000_000)
            let year = UpdateWindow(from: end.addingTimeInterval(-365 * 86_400), until: end)
            let updates = Updates(channel: nil)
            var pro = Entitlement.pro(updateWindows: [year])
            pro.renewalPrice = RenewalPrice(amount: 10, currency: "USD")
            let account = AccountModel(source: FakeEditionSource(pro), updater: updates.updater)
            await account.refresh()
            _ = updates.updater.mayCheck(inBackground: true)
            _ = updates.updater.offer(
                [end.addingTimeInterval(40 * 86_400)], released: { $0 }, version: { _ in "1.3.0" },
                isNewer: { $0 > $1 })
            updates.updater.checkEnded()
            try #require(updates.updater.uncovered != nil)
            return updates.view().environment(account)
        }
    }

    @MainActor
    struct Privacy {
        nonisolated static let now = Date(timeIntervalSince1970: 1_793_700_000)

        let switches: FakeReportSwitches
        let outbox = FakeReportOutbox()
        let model: ReportsModel

        init(
            available: Bool = true, on: Bool = false, waiting: ReportWaiting? = nil, managed: Bool = false,
            reports: Bool = false
        ) throws {
            switches = FakeReportSwitches(
                on: on ? [.crashReports: Self.now, .usageStatistics: Self.now] : [:], allowed: !managed)
            try outbox.setState(
                ReporterState(lastSent: on ? Self.now.addingTimeInterval(-86_400) : nil, waiting: waiting))
            if waiting != nil || reports {
                try outbox.add(Self.report(.crash, at: Self.now.addingTimeInterval(-3_600)))
                try outbox.add(Self.report(.usage, at: Self.now.addingTimeInterval(-7_200)))
            }
            if reports {
                let sent = Self.report(.hang, at: Self.now.addingTimeInterval(-90_000))
                try outbox.add(sent)
                try outbox.markSent(sent.id, at: Self.now.addingTimeInterval(-86_400))
            }
            let reporter =
                available
                ? Reporter(
                    switches: switches, outbox: outbox, transport: FakeReportTransport(),
                    reports: FakeDiagnosticReports(), host: FakeHostFacts(), library: { LibraryListing() },
                    audit: FakeAuditService(), hangs: FakeHangReports(),
                    app: ReportApp(version: "0.9.0", channel: .beta), clock: ManualClock(), now: { Self.now })
                : nil
            model = ReportsModel(switches: switches, reporter: reporter, now: { Self.now })
        }

        func view() -> some View {
            PrivacySettingsView(privacyPolicy: URL(string: "https://osmates.com/privacy") ?? URL(filePath: "/"))
                .environment(model)
        }

        func sheet(selecting id: UUID? = nil) -> some View {
            ReportsSheet(selection: id)
                .environment(model)
        }

        static func report(_ kind: ReportKind, at date: Date) -> OutboxReport {
            let app = ReportApp(version: "0.9.0", channel: .beta)
            let mac = ReportMac(model: "Mac16,11", macOS: "27.0.1", macOSBuild: "26A434")
            let envelope: ReportEnvelope
            switch kind {
            case .usage:
                envelope = ReportEnvelope(
                    app: app, mac: mac,
                    usage: UsageDay(
                        day: "2026-11-06", memoryGiB: 24, systems: [], crashes: UsageDay.Crashes(), truncated: false))
            case .hang:
                envelope = ReportEnvelope(
                    app: app, mac: mac,
                    hang: HangSummary(
                        day: "2026-11-05", process: .app, version: "0.9.0", milliseconds: 4200, threads: [],
                        binaries: []))
            case .crash:
                envelope = ReportEnvelope(
                    app: app, mac: mac,
                    crash: CrashSummary(
                        incident: "5EED0000-1234-4567-89AB-CDEF01234567", day: "2026-11-06", process: .daemon,
                        version: "0.9.0", runTime: nil,
                        exception: CrashSummary.Exception(type: "EXC_CRASH", signal: "SIGABRT", code: 0, subtype: nil),
                        termination: nil, frames: [], backtrace: [], images: []))
            }
            return OutboxReport(id: envelope.id, kind: kind, date: date, data: (try? envelope.encoded()) ?? Data())
        }
    }
}

// Synthetic accounts and Macs: example.com addresses, made-up team and Mac names, a sample machine ID.
@MainActor
enum AccountFixtures {
    nonisolated static let now = Date(timeIntervalSince1970: 1_800_000_000)
    nonisolated static let held = now.addingTimeInterval(200 * 86_400)

    struct TeamReports: TeamMacReportReading {
        var view: TeamMacReportView

        func teamReport() -> TeamMacReportView { view }
    }

    static func model(
        _ status: AccountStatus, _ entitlement: Entitlement,
        macs: [AccountMac] = [FakeAccountService.thisMac, FakeAccountService.otherMac], team: TeamMacReportView? = nil
    ) async -> AccountModel {
        let service = FakeAccountService(status: status, entitlement: entitlement, macs: macs)
        let model = AccountModel(
            source: service, account: service, teamReports: team.map(TeamReports.init),
            web: FakeWebAuthentication(.open),
            now: { now })
        await model.refresh()
        return model
    }

    // A made-up team, Acme, and the sample report.
    static var teamStates: [(String, AccountStatus, TeamMacReportView)] {
        let team = TeamMacReportSamples.team
        let view = { (state: TeamMacReportState?, kind: TeamMacReportView.Kind) in
            TeamMacReportView(team: team, state: state, report: TeamMacReportSamples.full, kind: kind)
        }
        return [
            ("team-signed-out", FakeAccountService.signedOut, view(nil, .preview)),
            (
                "team-waiting", FakeAccountService.signedIn,
                view(.init(team: team, teamName: "Acme", status: .waiting), .preview)
            ),
            (
                "team-active", FakeAccountService.signedIn,
                view(
                    .init(
                        team: team, teamName: "Acme", status: .active, lastReport: now,
                        sentReport: TeamMacReportSamples.full.id), .sent)
            ),
            (
                "team-no-seat", FakeAccountService.signedIn,
                view(.init(team: team, status: .refused, refusal: .seat), .preview)
            ),
        ]
    }

    static func signedIn(_ change: (inout AccountStatus) -> Void) -> AccountStatus {
        var status = FakeAccountService.signedIn
        change(&status)
        return status
    }

    static var heldOffline: AccountStatus {
        signedIn { $0.thisMac?.offlineUntil = held }
    }

    static var macs: [AccountMac] {
        let attic = AccountMac(
            id: mac("dev_01jbvh7pn9e3sv4bzq4rqk4m01"), name: "Attic", lastSeen: now.addingTimeInterval(-40 * 86_400),
            licensedSince: now.addingTimeInterval(-90 * 86_400), offlineUntil: held)
        let office = AccountMac(
            id: mac("dev_01jbvh7pn9e3sv4bzq4rqk4m02"), name: "Office", lastSeen: now.addingTimeInterval(-3 * 86_400))
        return [FakeAccountService.thisMac, FakeAccountService.otherMac, attic, office]
    }

    static var states: [(String, AccountStatus, Entitlement)] {
        let updates = [
            UpdateWindow(from: now.addingTimeInterval(-65 * 86_400), until: now.addingTimeInterval(300 * 86_400))
        ]
        let renewedLate = [
            UpdateWindow(from: now.addingTimeInterval(-430 * 86_400), until: now.addingTimeInterval(-65 * 86_400)),
            UpdateWindow(from: now.addingTimeInterval(-20 * 86_400), until: now.addingTimeInterval(345 * 86_400)),
        ]
        let confirmed = now.addingTimeInterval(14 * 86_400)
        let pro = Self.pro(validThrough: confirmed, updateWindows: updates)
        let team = Entitlement(
            edition: .team, basis: .account, features: Set(EditionFeature.allCases), validThrough: confirmed)
        let full = signedIn {
            $0.thisMac = nil
            $0.macsInUse = 3
        }
        return [
            ("signed-out", FakeAccountService.signedOut, .free(.account)),
            ("pro", FakeAccountService.signedIn, pro),
            (
                "pro-before-one", FakeAccountService.signedIn,
                Self.pro(validThrough: confirmed, updateWindows: nil, updatesFrom: "1.0.0")
            ),
            ("team", signedIn { $0.teams = ["Acme"] }, team),
            ("signed-in-free", FakeAccountService.signedIn, .free(.account)),
            (
                "renewed-late", FakeAccountService.signedIn,
                Self.pro(validThrough: confirmed, updateWindows: renewedLate)
            ),
            ("held-offline", heldOffline, Self.pro(validThrough: held, updateWindows: updates)),
            ("activated-offline", FakeAccountService.signedOut, Self.pro(validThrough: held, updateWindows: updates)),
            ("ended", FakeAccountService.signedIn, .free(.account, lapse: .ended(on: now))),
            (
                "release-after-updates", FakeAccountService.signedIn,
                .free(.account, lapse: .releaseAfterUpdates(updatesThrough: now))
            ),
            (
                "release-between-updates", FakeAccountService.signedIn,
                .free(
                    .account,
                    lapse: .releaseBetweenUpdates(
                        ended: now.addingTimeInterval(-65 * 86_400), renewed: now.addingTimeInterval(-20 * 86_400)))
            ),
            ("mac-limit", full, .free(.account, lapse: .macLimit(holders: ["Studio", "Attic", "Office"]))),
            (
                "removed", FakeAccountService.signedOut,
                .free(.account, lapse: .removedFromAccount(on: now.addingTimeInterval(-2 * 86_400)))
            ),
            ("locked", FakeAccountService.signedIn, .free(.account, lapse: .accountLocked)),
            (
                "unreachable", signedIn { $0.problem = .unreachable(since: now.addingTimeInterval(-3 * 86_400)) },
                pro
            ),
            ("keychain-unavailable", signedIn { $0.problem = .keychainUnavailable }, pro),
            (
                "revoke-failed",
                AccountStatus(availability: .signedOut, machineID: FakeHostIdentity.sampleID, problem: .revokeFailed),
                .free(.account)
            ),
        ]
    }

    // Pro's own features, since an entitlement with a Team feature is Team.
    static func pro(validThrough: Date, updateWindows: [UpdateWindow]?, updatesFrom: String? = nil) -> Entitlement {
        Entitlement(
            edition: .pro, basis: .account, features: Set(EditionFeature.allCases.filter { $0.edition == .pro }),
            updateWindows: updateWindows, updatesFrom: updatesFrom, validThrough: validThrough)
    }

    private static func mac(_ id: String) -> AccountMacID {
        guard let mac = AccountMacID(id) else { preconditionFailure("A sample Mac's ID.") }
        return mac
    }
}

// The image cache in a folder on a drive, attached or away, with no folder on disk (ADR-0068).
enum ScreenshotImageCache {
    static let drive = HostVolume(
        url: URL(filePath: "/Volumes/Samsung T7", directoryHint: .isDirectory), id: "T7", name: "Samsung T7",
        isInternal: false, isEjectable: true)
    static let folder = URL(filePath: "/Volumes/Samsung T7/OSMates Images", directoryHint: .isDirectory)

    static func location(attached: Bool) -> ImageCacheLocation {
        let chosen = ImageCacheFolder(
            path: folder.path, bookmark: Data(), volumeID: drive.id, volumeName: drive.name,
            pathOnVolume: "/OSMates Images")
        return ImageCacheLocation(
            defaultFolder: URL(filePath: "/Users/alex/Library/Caches/OSMates/Images", directoryHint: .isDirectory),
            settings: FakeLibrarySettings(imageCache: ImageCacheRecord(folder: chosen)),
            volumes: Volumes(isAttached: attached), files: Files())
    }

    struct Volumes: HostVolumes {
        let isAttached: Bool
        let startup = HostVolume(
            url: URL(filePath: "/", directoryHint: .isDirectory), id: "STARTUP", name: "Macintosh HD")

        func attached() -> [HostVolume] {
            isAttached ? [startup, ScreenshotImageCache.drive] : [startup]
        }

        func volume(holding url: URL) -> HostVolume? {
            url.path.hasPrefix(ScreenshotImageCache.drive.url.path)
                ? (isAttached ? ScreenshotImageCache.drive : nil) : startup
        }

        func bookmark(of folder: URL) throws -> Data { Data() }

        func resolve(_ bookmark: Data) -> (url: URL, isStale: Bool)? {
            isAttached ? (ScreenshotImageCache.folder, false) : nil
        }
    }

    struct Files: ImageCacheFiles {
        func survey(_ folder: URL) throws -> ImageCacheSurvey? {
            folder.path.hasPrefix(ScreenshotImageCache.drive.url.path)
                ? ImageCacheSurvey(size: 18_400_000_000, items: 2) : ImageCacheSurvey()
        }

        func copySize(from source: URL, to target: URL) throws -> UInt64 { 0 }
        func copy(from source: URL, to target: URL, progress: @escaping @Sendable (MoveProgress) -> Void) async throws {
        }
        func commit(from source: URL, to target: URL) throws {}
        func discardCopies(in folder: URL) {}
        func makeFolder(_ folder: URL) throws {}

        func room(at folder: URL) throws -> LibraryVolume {
            LibraryVolume(name: "Samsung T7", available: 1 << 40, free: 1 << 40)
        }
    }
}
