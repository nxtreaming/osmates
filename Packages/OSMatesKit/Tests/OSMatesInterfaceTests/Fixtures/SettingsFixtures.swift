import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

@testable import OSMatesInterface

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
                [end.addingTimeInterval(40 * 86_400)], running: "1.2.0", build: { _ in "1.3.0" }, released: { $0 },
                version: { _ in "1.3.0" })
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
