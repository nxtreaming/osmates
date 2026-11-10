import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

// Each pane at the Settings window's ideal and smallest widths, as tall as its form; the Reports sheet at its ideal and
// smallest sizes. The window's toolbar tabs, the confirmation dialogs, the sheet's presentation and the Agents tab,
// which holds the app's Apps view, do not draw here.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct AppSettingsScreenshots {
    let screenshots = Screenshots()

    @Test func general() async throws {
        for (state, status) in [
            ("running", LaunchAgentStatus.enabled), ("not-registered", .notRegistered),
            ("requires-approval", .requiresApproval),
        ] {
            let fixture = try await SettingsFixtures(service: status)
            try await shoot(fixture.general(), "settings-general", state)
        }
        let fixture = try await SettingsFixtures()
        try await shoot(fixture.general(showsDetails: true), "settings-general", "details")
        try await shoot(fixture.general(notificationsAreOff: true), "settings-general", "notifications-off")
        let away = try await SettingsFixtures(imageCacheAttached: false)
        try await shoot(away.general(), "settings-general", "image-cache-away")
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

    @Test func updates() async throws {
        let stable = SettingsFixtures.Updates(channel: nil)
        try await shoot(stable.view(), "settings-updates", "stable")
        let unavailable = SettingsFixtures.Updates(channel: nil, sparkle: false)
        try await shoot(unavailable.view(), "settings-updates", "unavailable")

        let notConnected = SettingsFixtures.Updates(channel: "beta")
        await notConnected.beta?.refresh()
        try await shoot(notConnected.view(), "settings-updates", "beta-not-connected")

        for (state, access) in [("beta-connected", BetaAccess.active), ("beta-rules", .rules)] {
            let connected = SettingsFixtures.Updates(channel: "beta", access: access)
            await connected.beta?.refresh()
            try await shoot(connected.view(), "settings-updates", state)
        }

        let refused = SettingsFixtures.Updates(channel: "beta", web: .refusal("access_denied"))
        await refused.beta?.refresh()
        await refused.beta?.connect()
        try await shoot(refused.view(), "settings-updates", "beta-failure")
    }

    // What the Mac runs and why, with its coverage, and what Pro adds (ADR-0164 point 18).
    @Test func account() async throws {
        let end = Date(timeIntervalSince1970: 1_800_000_000)
        let states: [(String, Entitlement)] = [
            ("free-from-source", .free(.builtFromSource)), ("beta", .beta), ("free", .free(.account)),
            ("pro", .pro(validThrough: end.addingTimeInterval(-300 * 86_400), updatesThrough: end)),
            ("ended", .free(.account, lapse: .ended(on: end))),
            ("release-after-updates", .free(.account, lapse: .releaseAfterUpdates(updatesThrough: end))),
        ]
        for (state, entitlement) in states {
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

    static func account(_ model: AccountModel) -> some View {
        AccountSettingsView(licenseAgreement: URL(string: "https://osmates.com/terms") ?? URL(filePath: "/"))
            .environment(model)
    }

    // A Pro Mac whose year of updates ended before the newest release: Sparkle offers it only through Install Anyway.
    @Test func updatesPastTheYear() async throws {
        let end = Date(timeIntervalSince1970: 1_800_000_000)
        let updates = SettingsFixtures.Updates(channel: nil)
        var pro = Entitlement.pro(updatesThrough: end)
        pro.renewalPrice = RenewalPrice(amount: 49, currency: "USD")
        let account = AccountModel(source: FakeEditionSource(pro), updater: updates.updater)
        await account.refresh()
        _ = updates.updater.mayCheck(inBackground: true)
        _ = updates.updater.offer(
            [end.addingTimeInterval(40 * 86_400)], released: { $0 }, version: { _ in "1.3.0" }, isNewer: { $0 > $1 })
        updates.updater.checkEnded()
        try #require(updates.updater.uncovered != nil)
        try await shoot(updates.view().environment(account), "settings-updates", "past-the-year")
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

    // A Settings pane is as tall as its form at each width.
    private func shoot(_ view: some View, _ surface: String, _ state: String) async throws {
        for (width, small) in [(SettingsPane.idealWidth, false), (SettingsPane.minimumWidth, true)] {
            let height = NSHostingView(rootView: view.frame(width: width)).fittingSize.height
            let size = CGSize(width: width, height: max(height, 200))
            try expectDrawn(await screenshots.shoot(view, surface: surface, state: state, size: size, small: small))
        }
    }

    // A List fills its rows on later turns, which LibraryShots waits for.
    private func shootSheet(_ view: some View, _ state: String) async throws {
        let shots = LibraryShots(screenshots: screenshots, surface: "reports-sheet")
        try await shots.expect(view, state, size: ReportsSheet.idealSize)
        try await shots.expect(view, state, small: true, size: ReportsSheet.minimumSize)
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

    let registration: ServiceRegistration
    let library: LibraryModel
    let commandLineModel: CommandLineModel

    init(
        service: LaunchAgentStatus = .enabled, commandLine: CommandLine = .off, ssh: Bool = false,
        patterns: [String] = [], imageCacheAttached: Bool = true
    ) async throws {
        registration = ServiceRegistration(
            control: FakeLaunchAgentControl(status: service), loginJob: FakeLaunchAgentControl(status: service),
            remoteHelper: FakeLaunchAgentControl(), isOnReadOnlyVolume: false, build: "build-1", openLoginItems: {},
            whenRegistered: {})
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
        library = LibraryModel(
            service: TracedService(supervisor),
            jobs: JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem()),
            reconnections: reconnections, ssh: Self.ssh(installed: ssh))
        if service == .enabled {
            _ = await library.load()
        }
        commandLineModel = CommandLineModel(setup: Self.commandLine(commandLine), situation: { .current })
    }

    // The app's service buttons, drawn here as the same controls.
    func general(notificationsAreOff: Bool = false, showsDetails: Bool = false) -> some View {
        GeneralSettingsView(notificationsAreOff: notificationsAreOff, showsDetails: showsDetails) {
            if registration.offersTryAgain {
                Button("Try Again") {}
            } else if registration.problem != nil {
                Button("Open Login Items Settings") {}
            } else {
                Button("Register") {}
            }
        }
        .environment(registration)
        .environment(library)
    }

    func commandLineView() -> some View {
        CommandLineSettingsView()
            .environment(library)
            .environment(commandLineModel)
    }

    static func ssh(installed: Bool) -> SSHSetup {
        SSHSetup(
            includeLines: "Include \"~/Library/Application Support/OSMates/ssh_config\"",
            createdLines: "Include \"~/Library/Application Support/OSMates/ssh_config\"",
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
        let beta: BetaModel?

        init(
            channel: String?, sparkle: Bool = true, access: BetaAccess? = nil,
            web: FakeWebAuthentication.Answer = .code("Y29kZS1vZi10aGUtbGluay0wMTIzNDU2Nzg5YWJjZGVmZ2g")
        ) {
            let fake = FakeSparkleUpdater()
            fake.automaticallyChecksForUpdates = true
            fake.allowsAutomaticUpdates = true
            fake.lastUpdateCheckDate = Date(timeIntervalSince1970: 1_793_700_000)
            updater = SoftwareUpdater(
                sparkle: sparkle ? fake : nil, channel: channel,
                suite: "com.osmates.tests.screenshots.\(UUID().uuidString)")
            guard channel == "beta" else {
                beta = nil
                updater.start(betaToken: nil)
                return
            }
            let secrets = FakeSecretStore()
            if access != nil {
                try? secrets.store("dG9rZW4tb2YtdGhlLW1hYy0wMTIzNDU2Nzg5YWJjZGVmZ2g", for: BetaAccount.tokenKey)
            }
            let account = BetaAccount(
                site: URL(string: "https://osmates.com") ?? URL(filePath: "/"),
                service: FakeBetaService(
                    token: .failure(.invalidRequest),
                    membership: .success(BetaMembership(name: "alex", access: access ?? .active))),
                web: FakeWebAuthentication(web), secrets: secrets)
            updater.start(betaToken: account.token)
            beta = BetaModel(account: account, updater: updater)
        }

        func view() -> some View {
            UpdatesSettingsView()
                .environment(updater)
                .environment(beta)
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
