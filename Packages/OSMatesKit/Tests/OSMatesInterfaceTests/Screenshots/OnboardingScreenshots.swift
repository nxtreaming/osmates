import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesInterface
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing
import UniformTypeIdentifiers

// The welcome, Finish Updating with the library's pending view, and Collect Diagnostics, over fakes. The sheets'
// presentation, the library's toolbar and the save panel do not draw here; the welcome's service buttons and beta
// connection are the app's views, drawn here as the same controls.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct OnboardingScreenshots {
    typealias Welcome = WelcomeView<Button<Text>, BetaStandIn>

    let screenshots = Screenshots()

    // MARK: - Welcome

    @Test func welcome() async throws {
        for (state, fixture) in [
            ("empty-library", try await OnboardingFixtures.Welcome()),
            ("with-machines", try await OnboardingFixtures.Welcome(machines: ["debian"])),
            ("beta-build", try await OnboardingFixtures.Welcome(beta: true)),
            ("service-problem", try await OnboardingFixtures.Welcome(service: .requiresApproval)),
        ] {
            try await shoot(
                fixture.view(), "welcome", state, size: Welcome.idealSize, smallest: Welcome.minimumSize)
        }
    }

    // MARK: - Finish Updating

    @Test func update() async throws {
        let fixture = OnboardingFixtures.Update()
        let model = fixture.model()
        await model.check()
        try #require(model.rows.count == 4)
        try await shootTable(fixture.sheet(model), "update-sheet", "pending")
        try await shootPending(fixture.pending(model), "pending")

        let finishing = Task { await model.finish() }
        try await eventually(timeout: .seconds(5)) { model.rows.first?.step == .suspending }
        try await shootPending(fixture.pending(model), "finishing")
        fixture.failTheDrain()
        await finishing.value
        try #require(model.failure != nil)
        try await shootTable(fixture.sheet(model), "update-sheet", "failed")
        try await shootPending(fixture.pending(model), "failed")

        for (state, situation) in [
            ("replaced", OnboardingFixtures.Update.Situation.replaced),
            ("needs-approval", .needsApproval), ("read-only", .readOnly), ("other-copy", .otherCopy),
        ] {
            let fixture = OnboardingFixtures.Update(situation)
            let model = fixture.model()
            await fixture.reach(model)
            try await shootPending(fixture.pending(model), state)
        }
    }

    // MARK: - Collect Diagnostics

    @Test func diagnostics() async throws {
        let fixture = try await OnboardingFixtures.Diagnostics()
        let model = fixture.model()
        await model.load()
        try #require(model.plan != nil)
        try await shootDiagnostics(fixture.view(model), "choosing")

        let unanswered = try await OnboardingFixtures.Diagnostics(answers: false)
        let alone = unanswered.model()
        await alone.load()
        try await shootDiagnostics(unanswered.view(alone), "no-answer")
        await alone.save(to: URL(filePath: "/Users/alex/Desktop/OSMates-Diagnostics.zip"))
        guard case .saved(_, _, let leftOut) = alone.phase else {
            Issue.record("\(alone.phase)")
            return
        }
        try #require(!leftOut.isEmpty)
        try await shootDiagnostics(unanswered.view(alone), "saved-left-out")

        fixture.logs.script = .hangs
        let saving = Task { await model.save(to: URL(filePath: "/Users/alex/Desktop/OSMates-Diagnostics.zip")) }
        try await eventually(timeout: .seconds(5)) { model.phase == .collecting(.readingLog) }
        try await shootDiagnostics(fixture.view(model), "collecting")
        model.cancel()
        await saving.value

        fixture.logs.script = .answers
        await model.save(to: URL(filePath: "/Users/alex/Desktop/OSMates-Diagnostics.zip"))
        try await shootDiagnostics(fixture.view(model), "saved")

        let failing = try await OnboardingFixtures.Diagnostics(writeFails: true)
        let refused = failing.model()
        await refused.load()
        await refused.save(to: URL(filePath: "/Volumes/Backup/OSMates-Diagnostics.zip"))
        try await shootDiagnostics(failing.view(refused), "failed")
    }

    // MARK: - Move to Applications

    // The alert's content as NSAlert lays it out, with the app's icon, which NSAlert takes from the app (ADR-0213). The
    // compiled icon reads at once, where Icon Services draws a placeholder first.
    @Test func moveToApplications() async throws {
        let compiled = ProcessInfo.processInfo.environment["OSMATES_SCREENSHOT_APP"].flatMap {
            NSImage(contentsOf: URL(filePath: $0).appending(path: "Contents/Resources/OSMates.icns"))
        }
        var size = CGSize.zero
        let view: @MainActor () -> NSView = {
            let alert = MoveToApplicationsAlert.make()
            alert.icon = compiled ?? screenshots.appIcon
            alert.layout()
            let content = alert.window.contentView ?? NSView()
            size = content.frame.size
            content.removeFromSuperview()
            return content
        }
        _ = view()
        try expectDrawn(await screenshots.shoot(view, surface: "move-to-applications", state: "launch", size: size))
    }

    // MARK: - Shooting

    private func shoot(
        _ view: some View, _ surface: String, _ state: String, size: CGSize, smallest: CGSize
    ) async throws {
        try expectDrawn(await screenshots.shoot(view, surface: surface, state: state, size: size))
        try expectDrawn(await screenshots.shoot(view, surface: surface, state: state, size: smallest, small: true))
    }

    private func shootDiagnostics(_ view: some View, _ state: String) async throws {
        try await shoot(
            view, "diagnostics", state, size: DiagnosticsView.idealSize, smallest: DiagnosticsView.minimumSize)
    }

    // Lists and tables fill their rows on later turns, which LibraryShots waits for.
    private func shootTable(_ view: some View, _ surface: String, _ state: String) async throws {
        let shots = LibraryShots(screenshots: screenshots, surface: surface)
        for (size, small) in [(FinishUpdatingView.idealSize, false), (FinishUpdatingView.minimumSize, true)] {
            try await shots.expect(view, state, small: small, size: size)
            try await expectContained(view, size: size)
        }
    }

    private func shootPending(_ view: some View, _ state: String) async throws {
        let shots = LibraryShots(screenshots: screenshots, surface: "update-pending")
        for (size, small) in [(LibraryShots.size, false), (LibraryShots.narrow, true)] {
            try await shots.expect(view, state, small: small)
            try await expectContained(view, size: size)
        }
    }

    // A table that is wider than its view scrolls sideways and cuts its last column off at the edge.
    private func expectContained(_ view: some View, size: CGSize) async throws {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(!window.isVisible)
        let tables = Self.tables(in: host)
        try #require(!tables.isEmpty)
        for table in tables {
            let width = try #require(table.enclosingScrollView?.contentView.bounds.width)
            #expect(table.frame.width <= width + 0.5, "\(size): \(table.frame.width) points in \(width)")
            for row in 0..<table.numberOfRows {
                for column in 0..<table.numberOfColumns {
                    let content = table.view(atColumn: column, row: row, makeIfNecessary: false)?.subviews ?? []
                    for view in content {
                        #expect(
                            view.fittingSize.height <= view.frame.height + 0.5,
                            "\(size): row \(row) column \(column) needs \(view.fittingSize.height) of \(view.frame.height)"
                        )
                    }
                }
            }
        }
    }

    private static func tables(in view: NSView) -> [NSTableView] {
        (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap(tables)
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

// Synthetic accounts and machines keep personal data out of screenshots.
@MainActor
enum OnboardingFixtures {
    static let links = WelcomeLinks(privacyPolicy: URL(filePath: "/"), termsOfService: URL(filePath: "/"))

    static func ssh() -> SSHSetup {
        SSHSetup(
            backup: "", command: "osmates", includeStatus: { .installed },
            install: {}, uninstall: {}, openTerminal: { _ in }, openVSCode: { _, _ in }, vsCodeAvailable: { false },
            macNetworks: { SSHSetup.Networks(subnets: [], addresses: []) })
    }

    @MainActor
    final class Checks {
        var isOn = true
    }

    // The library and osmatesd as a first launch finds them, with the person's choices off.
    @MainActor
    struct Welcome {
        let library: LibraryModel
        let registration: ServiceRegistration
        let welcome: WelcomeModel
        let reports: ReportsModel
        let beta: BetaModel?

        init(machines: [String] = [], beta: Bool = false, service: LaunchAgentStatus = .enabled) async throws {
            let store = FakeMachineStore()
            let supervisor = VirtualMachineSupervisor(
                networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(store: store),
                hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
            for name in machines {
                _ = try await supervisor.createMachine(
                    MachineRequest(
                        name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 16 << 30))
            }
            let jobs = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
            library = LibraryModel(
                service: supervisor, jobs: jobs, reconnections: AsyncStream { _ in }, ssh: OnboardingFixtures.ssh())
            _ = await library.load()
            registration = ServiceRegistration(
                control: FakeLaunchAgentControl(status: service, registeredBuild: "aaaa1111"),
                loginJob: FakeLaunchAgentControl(), remoteHelper: FakeLaunchAgentControl(),
                isOnReadOnlyVolume: false, build: "aaaa1111", openLoginItems: {}, whenRegistered: {})
            let suite = "com.osmates.tests.onboarding.\(UUID().uuidString)"
            UserDefaults().removePersistentDomain(forName: suite)
            let checks = Checks()
            welcome = WelcomeModel(
                library: library, registration: registration, preference: WelcomePreference(suite: suite),
                defaultUser: "alex", availableKeys: { [] },
                updates: WelcomeModel.UpdateChecks(
                    isOn: { checks.isOn }, set: { checks.isOn = $0 }, isUnchosen: { false }))
            reports = ReportsModel(switches: FakeReportSwitches(), reporter: Self.reporter())
            if beta {
                let account = BetaAccount(
                    site: URL(filePath: "/"),
                    service: FakeBetaService(
                        token: .failure(.invalidRequest), membership: .failure(.invalidRequest)),
                    web: FakeWebAuthentication(.code("code")), secrets: FakeSecretStore())
                let model = BetaModel(account: account, updater: SoftwareUpdater(sparkle: nil, channel: "beta"))
                await model.refresh()
                self.beta = model
            } else {
                self.beta = nil
            }
        }

        static func reporter() -> Reporter {
            Reporter(
                switches: FakeReportSwitches(), outbox: FakeReportOutbox(), transport: FakeReportTransport(),
                reports: FakeDiagnosticReports(), host: FakeHostFacts(), library: { LibraryListing() },
                audit: FakeAuditService(), hangs: FakeHangReports(),
                app: ReportApp(version: "0.1.0", channel: .release), clock: ManualClock(), now: { .now })
        }

        func view() -> some View {
            WelcomeView(
                icon: NSWorkspace.shared.icon(for: .applicationBundle), links: OnboardingFixtures.links,
                chooseAnotherSystem: {}, connectAgent: {}
            ) {
                Button {
                } label: {
                    Text(verbatim: RecoveryAction.openLoginItems.title())
                }
            } betaConnection: { _ in
                BetaStandIn()
            }
            .environment(welcome)
            .environment(registration)
            .environment(library)
            .environment(reports)
            .environment(beta)
        }
    }

    // An earlier osmatesd that still runs a machine, one that is still starting, one on an engine this update changes,
    // and a job.
    @MainActor
    struct Update {
        enum Situation {
            case pending, replaced, needsApproval, readOnly, otherCopy
        }

        static let machine = UpdatePlan.Item(
            id: "A1B2C3D4-0000-4000-8000-000000000001", name: "debian", kind: .machine, library: true,
            engineRevision: "e1", memory: 4 << 30, state: "running")
        static let starting = UpdatePlan.Item(
            id: "A1B2C3D4-0000-4000-8000-000000000002", name: "fedora", kind: .machine, library: true,
            engineRevision: "e1", memory: 4 << 30, state: "running", refusal: "it is still starting")
        static let engine = UpdatePlan.Item(
            id: "A1B2C3D4-0000-4000-8000-000000000003", name: "windows-11", kind: .machine, library: true,
            engine: true, engineRevision: "e0", memory: 8 << 30, state: "running")
        static let job = UpdatePlan.Item(
            id: "job-0123456789ab", name: "vm exec debian", kind: .job, state: "running on debian")
        static let application = "/Applications/OSMates.app"

        let situation: Situation
        let app = FakeInstalledApp(own: .build(FakeInstalledApp.b))
        let agent = FakeLaunchAgentControl(registeredBuild: FakeInstalledApp.a.signature)
        let service: FakeUpdateService

        init(_ situation: Situation = .pending) {
            self.situation = situation
            let identity = ServiceIdentity(
                build: FakeInstalledApp.a,
                application: situation == .otherCopy ? "/Users/alex/Downloads/OSMates.app" : Self.application,
                processIdentifier: 512, phase: .outdated)
            service = FakeUpdateService(
                identity: identity,
                plan: UpdatePlan(
                    phase: .outdated, room: 100 << 30, items: [Self.machine, Self.starting, Self.engine, Self.job]))
        }

        func model() -> UpdateModel {
            let transition = UpdateTransition(
                service: service, app: app, agent: agent, loginJob: FakeLaunchAgentControl(),
                remoteHelper: FakeLaunchAgentControl(), lock: FakeBundleLock(),
                lockFile: URL(filePath: "/tmp/finish-update.lock"), processIdentifier: 300, isIdle: { true },
                timing: UpdateTransition.Timing(
                    poll: .milliseconds(10), registerRetry: (.milliseconds(10), .milliseconds(100)),
                    identityWait: .milliseconds(200), bringBackWait: .milliseconds(200)))
            return UpdateModel(transition: transition, installedVersion: "0.2.99", relaunch: {})
        }

        // The update ends in a situation the app reaches by itself.
        func reach(_ model: UpdateModel) async {
            switch situation {
            case .pending, .otherCopy:
                await model.check()
            case .replaced:
                app.replace(with: AppBuild(version: "0.3.0", signature: "dddd4444"))
                await model.check()
            case .readOnly:
                app.isOnReadOnlyVolume = true
                await model.check()
            case .needsApproval:
                agent.requireApproval()
                service.set(plan: UpdatePlan(phase: .outdated, room: 100 << 30, items: [Self.machine]))
                service.onDrain { plan in
                    var ready = plan
                    ready.phase = .ready
                    ready.items = []
                    return ready
                }
                await model.check()
                await model.finish()
            }
        }

        // The drain suspends the first machine until the test fails its step.
        func failTheDrain() {
            var failing = Self.machine
            failing.step = .failed
            failing.reason = "its memory could not be saved"
            service.set(
                plan: UpdatePlan(
                    phase: .draining, room: 100 << 30, items: [failing, Self.starting, Self.engine, Self.job]))
        }

        func sheet(_ model: UpdateModel) -> some View {
            prepareDrain()
            return FinishUpdatingView()
                .environment(model)
        }

        private func prepareDrain() {
            service.onDrain { plan in
                var draining = plan
                draining.phase = .draining
                draining.items[0].step = .suspending
                return draining
            }
        }

        func pending(_ model: UpdateModel) -> some View {
            LibraryShell(
                selection: .constant(nil), machineView: .constant(.overview),
                sections: LibrarySections(entries: LibraryFixtures.items().filter { $0.isInLibrary }),
                detail: .updatePending, search: .constant(""),
                unavailable: LibraryUnavailable(explanation: "", waitingFile: nil),
                destination: { _ in EmptyView() },
                updatePending: {
                    UpdatePendingView()
                        .environment(model)
                        .environment(
                            ServiceRegistration(
                                control: FakeLaunchAgentControl(status: .requiresApproval),
                                loginJob: FakeLaunchAgentControl(), remoteHelper: FakeLaunchAgentControl(),
                                isOnReadOnlyVolume: false, build: nil, openLoginItems: {}, whenRegistered: {}))
                },
                serviceActions: { EmptyView() })
        }
    }

    // osmatesd with a running machine, a report folder and a log, as Help > Collect Diagnostics… reads them.
    @MainActor
    struct Diagnostics {
        nonisolated static let date = Date(timeIntervalSince1970: 1_793_170_992)

        let supervisor: VirtualMachineSupervisor
        let service: TracedService
        let logs = FakeSystemLog()
        let writeFails: Bool

        init(answers: Bool = true, writeFails: Bool = false) async throws {
            let store = FakeMachineStore()
            supervisor = VirtualMachineSupervisor(
                networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(store: store),
                hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(running: [7]), processIdentifier: 1,
                version: "1")
            service = TracedService(supervisor)
            self.writeFails = writeFails
            for name in ["debian", "ubuntu"] {
                _ = try await supervisor.createMachine(
                    MachineRequest(name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
            }
            let debian = try #require(try await supervisor.virtualMachines().first { $0.name == "debian" })
            _ = try await supervisor.startMachine(named: "debian")
            _ = try await supervisor.checkIn(debian.id, worker: 7, control: FakeMachineControl())
            try await supervisor.report(.running, detail: nil, for: debian.id)
            if !answers {
                service.statusScript = .hangs
            }
        }

        func model() -> DiagnosticsModel {
            let reports = FakeDiagnosticReports()
            let collector = DiagnosticsCollector(
                service: service, jobs: FakeJobList(), audit: FakeAuditService(), daemonLog: FakeDaemonLog(),
                log: logs, reports: reports, host: FakeHostFacts(),
                app: AppFacts(build: nil, path: "/Applications/OSMates.app", channel: nil, agents: []),
                bounds: DiagnosticsCollector.Bounds(
                    answer: .milliseconds(300), log: .seconds(5), agent: .milliseconds(200)))
            let writeFails = writeFails
            return DiagnosticsModel(
                collector: collector, selecting: "debian",
                write: { url, _ in
                    if writeFails {
                        throw CocoaError(.fileWriteVolumeReadOnly, userInfo: [NSFilePathErrorKey: url.path])
                    }
                },
                now: { Self.date }, timeZone: { TimeZone(identifier: "Europe/Berlin") ?? .gmt })
        }

        func view(_ model: DiagnosticsModel) -> some View {
            DiagnosticsView(model: model)
        }
    }
}

// Settings > Updates' BetaConnectionView is the app's: the welcome's slot shows its words and button for a Mac not
// connected yet.
struct BetaStandIn: View {
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(verbatim: "Beta updates come to a Mac connected with your Discord account.")
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
            } label: {
                Text(verbatim: "Connect…")
            }
        }
    }
}
