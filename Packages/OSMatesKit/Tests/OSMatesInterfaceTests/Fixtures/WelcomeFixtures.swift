import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesInterface
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Synchronization
import Testing

// The Welcome window's journey over osmatesd's supervisor on fakes, the service registration, the account, reports and
// agent apps, as the window's pages draw them. Names, sizes and accounts are synthetic.
@MainActor
final class WelcomeFixture {
    // Agent apps as `osmates mcp install` finds them, whose Connect marks their file connected.
    final class Clients: Sendable {
        let apps = Mutex<[AgentApp]>([])

        func install(_ id: String, name: String, connected: Bool = false, application: URL? = nil) {
            apps.withLock { $0.append(Self.app(id, name: name, connected: connected, application: application)) }
        }

        static func app(_ id: String, name: String, connected: Bool, application: URL? = nil) -> AgentApp {
            AgentApp(
                id: id, name: name, installed: .yes,
                files: [
                    AgentApp.File(
                        url: URL(filePath: "/Users/alex/.\(id).json"), path: "~/.\(id).json",
                        state: connected ? .connected(.full) : .notConnected)
                ], nextStep: .newSession, application: application)
        }

        func setup() -> AgentAppsSetup {
            AgentAppsSetup(
                apps: { [self] in apps.withLock { $0 } },
                plan: { [self] id, _ in
                    AgentAppPlan(
                        changes: [
                            AgentAppPlan.Change(file: "~/.\(id).json", lines: [.init(.added, "osmates")], backup: nil)
                        ],
                        apply: { [self] in
                            apps.withLock { apps in
                                apps = apps.map {
                                    $0.id == id
                                        ? Self.app(id, name: $0.name, connected: true, application: $0.application)
                                        : $0
                                }
                            }
                        })
                },
                terminalCommand: { id, _ in "osmates mcp install \(id)" }, canRegister: true)
        }
    }

    nonisolated static let now = Date(timeIntervalSince1970: 1_793_500_000)
    static let callback = URL(string: "com.osmates:/oauth/callback?code=c0de&state=s7ate")

    let store = FakeMachineStore()
    let images = FakeImageProvider()
    let restoreImages = FakeRestoreImageCatalog()
    let supervisor: VirtualMachineSupervisor
    let jobs: JobQueue
    let service: TracedService
    let library: LibraryModel
    let control: FakeLaunchAgentControl
    let registration: ServiceRegistration
    let clock = ManualClock()
    let clients = Clients()
    let agentApps: AgentAppsModel
    let suite = "com.osmates.tests.welcome-shots.\(UUID().uuidString)"
    private var following: Task<Void, Never>?

    init(host: HostCapacity = .fake, service status: LaunchAgentStatus = .enabled) {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(),
            library: .fake(store: store, images: images, restoreImages: restoreImages, host: host),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
        jobs = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
        service = TracedService(supervisor)
        let library = LibraryModel(
            service: service, jobs: jobs, reconnections: AsyncStream { _ in }, ssh: OnboardingFixtures.ssh(),
            timing: LibraryModel.Timing(
                eventWait: .milliseconds(200), creationPoll: .milliseconds(20), thumbnailPoll: .milliseconds(20),
                retry: .milliseconds(20)))
        self.library = library
        control = FakeLaunchAgentControl(status: status)
        registration = ServiceRegistration(
            control: control, loginJob: FakeLaunchAgentControl(status: .notRegistered),
            remoteHelper: FakeLaunchAgentControl(status: .notRegistered), isOnReadOnlyVolume: false,
            build: "build-1", openLoginItems: {}, whenRegistered: { _ = await library.load() },
            registerRetry: (.milliseconds(5), .milliseconds(50)))
        agentApps = AgentAppsModel(setup: clients.setup())
        UserDefaults().removePersistentDomain(forName: suite)
    }

    deinit {
        UserDefaults().removePersistentDomain(forName: suite)
    }

    func reports(beta: Bool = false) -> ReportsModel {
        let switches = FakeReportSwitches()
        let reporter = Reporter(
            switches: switches, outbox: FakeReportOutbox(), transport: FakeReportTransport(),
            reports: FakeDiagnosticReports(), host: FakeHostFacts(), library: { LibraryListing() },
            audit: FakeAuditService(), hangs: FakeHangReports(),
            app: ReportApp(version: "0.2.0", channel: beta ? .beta : .release), clock: ManualClock(),
            now: { Self.now })
        return ReportsModel(switches: switches, reporter: reporter, now: { Self.now })
    }

    func account(_ fake: FakeAccountService = FakeAccountService(), answer: FakeWebAuthentication.Answer? = nil)
        -> AccountModel
    {
        let link = Self.callback.map(FakeWebAuthentication.Answer.link) ?? .open
        return AccountModel(source: fake, account: fake, web: FakeWebAuthentication(answer ?? link))
    }

    func journey(
        _ opening: WelcomeJourney.Opening = .firstLaunch, account: AccountModel? = nil, reports: ReportsModel? = nil,
        questions: AgentQuestions? = nil
    ) -> WelcomeJourney {
        WelcomeJourney(
            opening: opening, record: WelcomeRecord(suite: suite), library: library, registration: registration,
            account: account, reports: reports ?? ReportsModel(switches: FakeReportSwitches(), reporter: nil),
            agentApps: agentApps, questions: questions, updates: nil, defaultUser: "alex",
            availableKeys: { ["ssh-ed25519 AAAA alex@mac"] }, open: { _ in }, clock: clock)
    }

    // osmatesd's waiting questions, as the Agent Question window and the last page read them.
    func questions(_ asked: [ApprovalRequest]) async throws -> AgentQuestions {
        let approvals = ApprovalModel(access: FakeAgentAccess(AgentPermissions(questions: asked)))
        let following = approvals.follow()
        defer { following.cancel() }
        try await eventually(timeout: .seconds(5)) { approvals.current != nil }
        return AgentQuestions(
            approvals: approvals,
            remoteMacs: RemoteMacsModel(devices: FakeRemoteDeviceService(), connect: { _ in FakeLineChannel() }))
    }

    func handlers(_ screenshots: Screenshots, beta: Bool = false) -> WelcomeHandlers {
        WelcomeHandlers(
            appIcon: screenshots.appIcon, privacyPolicy: URL(filePath: "/"), termsOfService: URL(filePath: "/"),
            updatesItself: true, isBeta: beta,
            opened: { url, _ in OpenedFile(name: url.lastPathComponent, content: .otherKind) })
    }

    // The library follows its creations' jobs as the app's does.
    func follow() {
        following = following ?? Task { await library.run() }
    }

    func stop() {
        following?.cancel()
        following = nil
    }

    // Through page 1 and, when it shows, the service's registration.
    func toTheMachinePage(_ journey: WelcomeJourney, goal: WelcomeGoal) async {
        await journey.begin()
        journey.goal = goal
        for _ in 0..<2 where journey.page != .machine {
            await journey.primary()
        }
    }

    // The desktop's password, so Create can start.
    func typePassword(_ journey: WelcomeJourney) {
        journey.machine.desktopForm?.password = "secret"
        journey.machine.desktopForm?.passwordConfirmation = "secret"
    }

    // Downloads stop at their first step, which the shot shows.
    func holdDownloads(at step: CreationStep) async {
        await images.setSteps([step])
        await images.holdRequests()
    }

    func releaseDownloads() async {
        await images.release()
    }
}
