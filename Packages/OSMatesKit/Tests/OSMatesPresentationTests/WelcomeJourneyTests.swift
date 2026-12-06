import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Synchronization
import Testing

// ADR-0236: the Welcome window's journey over the library, the service registration, the account, reports and agent
// apps, with osmatesd's supervisor on fakes and the welcome's own clock.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct WelcomeJourneyTests {
    final class Outside {
        var links: [WelcomeLink] = []
        var loginItems = 0
        var notificationAsks = 0
    }

    // Agent apps as `osmates mcp install` finds them, whose Connect marks their file connected.
    final class Clients: Sendable {
        let apps = Mutex<[AgentApp]>([])

        func install(_ id: String, connected: Bool = false) {
            apps.withLock { $0.append(Self.app(id, connected: connected)) }
        }

        static func app(_ id: String, connected: Bool) -> AgentApp {
            AgentApp(
                id: id, name: id.capitalized, installed: .yes,
                files: [
                    AgentApp.File(
                        url: URL(filePath: "/Users/me/.\(id).json"), path: "~/.\(id).json",
                        state: connected ? .connected(.full) : .notConnected)
                ], nextStep: .newSession)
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
                                apps = apps.map { $0.id == id ? Self.app(id, connected: true) : $0 }
                            }
                        })
                },
                terminalCommand: { id, _ in "osmates mcp install \(id)" }, canRegister: true)
        }
    }

    nonisolated static let now = Date(timeIntervalSince1970: 1_793_500_000)
    static let callback = URL(string: "com.osmates:/oauth/callback?code=c0de&state=s7ate")
    static let keys = ["ssh-ed25519 AAAA me@mac"]

    let store = FakeMachineStore()
    let images = FakeImageProvider()
    let restoreImages = FakeRestoreImageCatalog()
    let launcher = FakeWorkerLauncher()
    let machineControl = FakeMachineControl(display: DisplaySpec(width: 1280, height: 800))
    let activation = ActivationRecorder()
    let supervisor: VirtualMachineSupervisor
    let jobs: JobQueue
    let service: ForwardingService
    let library: LibraryModel
    let control: FakeLaunchAgentControl
    let registration: ServiceRegistration
    let clock = ManualClock()
    let outside = Outside()
    let clients = Clients()
    let agentApps: AgentAppsModel
    let suite = "com.osmates.tests.journey.\(UUID().uuidString)"

    init() {
        self.init(host: .fake, service: .notRegistered)
    }

    init(host: HostCapacity = .fake, service status: LaunchAgentStatus) {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher,
            library: .fake(store: store, images: images, restoreImages: restoreImages, host: host),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(
                workerExit: .milliseconds(200), powerOffTimeout: .milliseconds(100),
                forceQuitTimeout: .milliseconds(100)))
        jobs = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
        service = ForwardingService(supervisor)
        let library = LibraryModel(
            service: service, jobs: jobs, reconnections: AsyncStream { _ in }, ssh: SSHRecorder().setup(),
            timing: LibraryModel.Timing(
                eventWait: .milliseconds(200), creationPoll: .milliseconds(20), thumbnailPoll: .milliseconds(20),
                retry: .milliseconds(20)),
            activation: activation.activation)
        self.library = library
        let outside = outside
        library.asksToNotify = { outside.notificationAsks += 1 }
        control = FakeLaunchAgentControl(status: status)
        registration = ServiceRegistration(
            control: control, loginJob: FakeLaunchAgentControl(status: .notRegistered),
            remoteHelper: FakeLaunchAgentControl(status: .notRegistered), isOnReadOnlyVolume: false,
            build: "build-1", openLoginItems: { outside.loginItems += 1 },
            whenRegistered: { _ = await library.load() },
            registerRetry: (.milliseconds(5), .milliseconds(50)))
        agentApps = AgentAppsModel(setup: clients.setup())
    }

    func reports(available: Bool = true, allowed: Bool = true) -> ReportsModel {
        let switches = FakeReportSwitches(allowed: allowed)
        let reporter = Reporter(
            switches: switches, outbox: FakeReportOutbox(), transport: FakeReportTransport(),
            reports: FakeDiagnosticReports(), host: FakeHostFacts(), library: { LibraryListing() },
            audit: FakeAuditService(), hangs: FakeHangReports(), app: ReportApp(version: "0.1.0", channel: .release),
            clock: ManualClock(), now: { Self.now })
        return ReportsModel(switches: switches, reporter: available ? reporter : nil, now: { Self.now })
    }

    func account(_ fake: FakeAccountService = FakeAccountService(), answer: FakeWebAuthentication.Answer? = nil)
        -> AccountModel
    {
        let link = Self.callback.map(FakeWebAuthentication.Answer.link) ?? .open
        return AccountModel(source: fake, account: fake, web: FakeWebAuthentication(answer ?? link))
    }

    func journey(
        _ opening: WelcomeJourney.Opening = .firstLaunch, account: AccountModel? = nil, reports: ReportsModel? = nil,
        updates: SoftwareUpdater? = nil
    ) -> WelcomeJourney {
        let outside = outside
        return WelcomeJourney(
            opening: opening, record: WelcomeRecord(suite: suite), library: library, registration: registration,
            account: account, reports: reports ?? self.reports(available: false), agentApps: agentApps,
            questions: nil, updates: updates, defaultUser: "me", availableKeys: { Self.keys },
            open: { outside.links.append($0) }, clock: clock)
    }

    func removeSuite() {
        UserDefaults().removePersistentDomain(forName: suite)
    }

    func item(_ name: String) -> LibraryEntry? {
        library.items.first { $0.name == name }
    }

    func creations(of image: String) async throws -> [String] {
        try await jobs.jobs().filter { $0.kind == .createMachine }.map(\.machine).filter { name in
            library.items.first { $0.name == name }?.creation?.request.image == image
        }
    }

    // Through page 1 and, when it shows, the service's registration.
    func toTheMachinePage(_ journey: WelcomeJourney, goal: WelcomeGoal) async {
        await journey.begin()
        journey.goal = goal
        for _ in 0..<2 where journey.page != .machine {
            await journey.primary()
        }
    }

    // MARK: - Pages

    @Test func aNewPersonWithoutAgentAppsSeesStartServiceMachineAndFinish() async {
        defer { removeSuite() }
        let journey = journey()

        await journey.begin()

        #expect(journey.isReady && journey.page == .start && journey.goal == .desktop)
        #expect(journey.pages == [.start, .service, .machine, .finish])
        #expect(journey.buttons == WelcomeButtons(canGoBack: false, primary: WelcomeButton(.continue)))
    }

    // An agent app on this Mac makes Both the default, which asks to connect it.
    @Test func anAgentAppFoundSuggestsBothAndAddsTheAgentsPage() async {
        defer { removeSuite() }
        clients.install("zed")
        let journey = journey()

        await journey.begin()

        #expect(journey.goal == .both)
        #expect(journey.pages == [.start, .service, .machine, .agents, .finish])
    }

    @Test func theGoalDecidesTheAgentsPageOnceAnswered() async {
        defer { removeSuite() }
        let journey = journey()
        await journey.begin()

        journey.goal = .agents
        await journey.primary()

        #expect(WelcomeRecord(suite: suite).goal == .agents)
        #expect(journey.pages.contains(.agents))
    }

    // Sign-in and reports show only in a build that has them, and reports not when a profile turned them off.
    @Test func theBuildDecidesAccountAndReports() async {
        defer { removeSuite() }
        control.set(.enabled)
        let signedOut = journey(account: account(), reports: reports())
        await signedOut.begin()
        #expect(signedOut.pages == [.start, .machine, .account, .reports, .finish])

        let source = journey(
            account: account(FakeAccountService(status: AccountStatus(availability: .notInThisBuild))),
            reports: reports(allowed: false))
        await source.begin()
        #expect(source.pages == [.start, .machine, .finish])
    }

    // A person who passed the old welcome, with machines and the service on, sees only what is left.
    @Test func aLibraryWithMachinesSkipsStartAndTheFirstMachine() async throws {
        defer { removeSuite() }
        control.set(.enabled)
        _ = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        clients.install("zed")
        let journey = journey(account: account(), reports: reports())

        await journey.begin()

        #expect(journey.pages == [.account, .reports, .agents, .finish])
        #expect(journey.page == .account && !journey.buttons.canGoBack)
    }

    // With the service off the library can't be read; once it is on, the machines already there skip page 3.
    @Test func machinesFoundOnceTheServiceIsOnSkipTheFirstMachine() async throws {
        defer { removeSuite() }
        _ = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let journey = journey()
        await journey.begin()
        #expect(journey.page == .start)

        await journey.primary()
        await journey.primary()

        #expect(journey.page == .finish && journey.finish == .noMachine)
    }

    @Test func aSignedInTesterWithAConnectedAgentSeesReportsAndFinish() async throws {
        defer { removeSuite() }
        control.set(.enabled)
        _ = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        clients.install("zed", connected: true)
        let journey = journey(
            account: account(FakeAccountService(status: FakeAccountService.signedIn, entitlement: .pro())),
            reports: reports())

        await journey.begin()

        #expect(journey.pages == [.reports, .finish])
    }

    @Test func helpShowsEveryPageOfTheBuildAndTheRememberedGoal() async {
        defer { removeSuite() }
        control.set(.enabled)
        WelcomeRecord(suite: suite).remember(.agents)
        let journey = journey(.help, account: account(), reports: reports())

        await journey.begin()

        #expect(journey.pages == WelcomeJourney.Page.allCases)
        #expect(journey.page == .start && journey.goal == .agents)
    }

    // Get Started… is about a machine: sign-in and reports, which the first run asked, stay in Settings.
    @Test func getStartedOpensAtTheFirstMachineWithTheRememberedGoal() async {
        defer { removeSuite() }
        control.set(.enabled)
        WelcomeRecord(suite: suite).remember(.desktop)
        let journey = journey(.emptyLibrary, account: account(), reports: reports())

        await journey.begin()

        #expect(journey.page == .machine && journey.machine.phase == .choosing)
        #expect(journey.machine.desktop?.id == MachineTemplate.ubuntuDesktopID)
        #expect(journey.pages == [.machine, .finish])
    }

    // MARK: - The background service

    @Test func continueRegistersThenMovesOnAndSaysSo() async {
        defer { removeSuite() }
        let journey = journey()
        await journey.begin()
        await journey.primary()
        #expect(journey.page == .service && journey.service.state == .asking)

        await journey.primary()

        #expect(control.calls == ["register"])
        #expect(journey.page == .machine && journey.notice?.announcement == .serviceOn)
        #expect(journey.buttons.canGoBack)
        await journey.back()
        #expect(journey.page == .service && journey.service.state == .done)
        #expect(journey.buttons.primary == WelcomeButton(.continue))
    }

    // The approval in Login Items has no callback: page 2 reads it every 2 seconds of its clock and moves on.
    @Test func anApprovalIsNoticedAndContinuesByItself() async throws {
        defer { removeSuite() }
        control.requireApproval()
        let journey = journey()
        await journey.begin()
        await journey.primary()
        await journey.primary()
        #expect(journey.page == .service && journey.service.state == .waitingForApproval)
        #expect(journey.buttons.primary == WelcomeButton(.openLoginItems))
        await journey.primary()
        #expect(outside.loginItems == 1)
        let running = Task { await journey.run() }

        control.set(.enabled)
        try await eventually(timeout: .seconds(3)) { clock.sleepers == 1 }
        clock.advance(by: .seconds(1))
        try await eventually(timeout: .seconds(3)) { clock.sleepers == 1 }
        clock.advance(by: .seconds(1))

        try await eventually(timeout: .seconds(3)) { journey.page == .machine }
        #expect(journey.notice?.announcement == .serviceOn)
        running.cancel()
    }

    // The app reads the status again as it becomes active, which may find the approval before page 2's own read.
    @Test func anApprovalTheAppReadsFirstStillContinues() async throws {
        defer { removeSuite() }
        control.requireApproval()
        let journey = journey()
        await journey.begin()
        await journey.primary()
        await journey.primary()
        #expect(journey.service.state == .waitingForApproval)
        let running = Task { await journey.run() }

        control.set(.enabled)
        registration.refresh()
        #expect(journey.service.state == .done && journey.page == .service)
        try await eventually(timeout: .seconds(3)) { clock.sleepers == 1 }
        clock.advance(by: .seconds(1))

        try await eventually(timeout: .seconds(3)) { journey.page == .machine }
        #expect(journey.notice?.announcement == .serviceOn && library.isLoaded)
        running.cancel()
    }

    @Test func aFailureOffersTryAgainAndAReport() async {
        defer { removeSuite() }
        control.answer(.failed("The operation couldn't be completed."))
        let journey = journey()
        await journey.begin()
        await journey.primary()
        await journey.primary()

        guard case .failed = journey.service.state else {
            Issue.record("\(journey.service.state)")
            return
        }
        #expect(journey.buttons.primary.action == .tryAgain)
        #expect(journey.buttons.secondary == WelcomeButton(.reportProblem))
        await journey.secondary()
        #expect(outside.links == [.reportProblem])
        await journey.primary()
        #expect(journey.page == .machine, "the second try registered")
    }

    @Test func aCopyWithoutItsServiceOffersTheDownloadPage() async {
        defer { removeSuite() }
        control.answer(.missingFromApp)
        let journey = journey()
        await journey.begin()
        await journey.primary()
        await journey.primary()

        #expect(journey.service.state == .missingFromApp)
        await journey.primary()
        #expect(outside.links == [.downloadPage] && journey.page == .service)
    }

    // Registered but silent: the first machine's page says so after 20 seconds of the welcome's clock.
    @Test func aServiceThatDoesNotAnswerSaysSoAfter20Seconds() async throws {
        defer { removeSuite() }
        control.set(.enabled)
        service.interrupt(with: ServiceError.launchFailed("osmatesd"))
        let journey = journey()
        let beginning = Task { await journey.begin() }
        try await eventually(timeout: .seconds(3)) { clock.sleepers == 1 }
        clock.advance(by: .seconds(20))
        await beginning.value
        #expect(journey.page == .start)

        let moving = Task { _ = await journey.primary() }
        try await eventually(timeout: .seconds(3)) { clock.sleepers == 1 }
        clock.advance(by: .seconds(19))
        #expect(journey.machine.phase == .loading)
        clock.advance(by: .seconds(1))
        await moving.value

        guard case .notAnswering = journey.machine.phase else {
            Issue.record("\(journey.machine.phase)")
            return
        }
        #expect(journey.buttons.primary.action == .tryAgain)
        service.restart(as: supervisor)
        await journey.primary()
        #expect(journey.machine.phase == .choosing)
    }

    // MARK: - The first machine

    @Test func aDesktopNeedsAPasswordThenCreatesUbuntusDesktop() async throws {
        defer { removeSuite() }
        let journey = journey()
        await toTheMachinePage(journey, goal: .desktop)
        let form = try #require(journey.machine.desktopForm)

        #expect(journey.machine.desktop?.id == MachineTemplate.ubuntuDesktopID && form.name == "Ubuntu")
        #expect(journey.machine.offers.map(\.id).contains("windows"))
        #expect(
            !journey.machine.canCreate && journey.buttons.primary == WelcomeButton(.createMachines(1), isEnabled: false)
        )
        #expect(journey.buttons.secondary == WelcomeButton(.createLater))
        form.password = "secret"
        form.passwordConfirmation = "secret"
        #expect(journey.machine.canCreate)

        await journey.primary()

        #expect(journey.machine.phase == .created && journey.page == .finish)
        #expect(service.calls("storageEstimate") >= 1)
        try await eventually(timeout: .seconds(3)) { item("Ubuntu")?.isCreation == true }
        let request = try #require(item("Ubuntu")?.creation?.request)
        #expect(request.image == MachineTemplate.ubuntuDesktopID && request.user == "me")
        #expect(request.authorizedKeys == Self.keys)
        #expect(journey.machine.creations.map(\.name) == ["Ubuntu"])
        #expect(journey.finish == .creating("Ubuntu"))
        #expect(outside.notificationAsks == 0, "a Linux creation asks nothing")
    }

    // A password typed stays when another desktop that takes one is chosen.
    @Test func switchingTheDesktopKeepsThePassword() async throws {
        defer { removeSuite() }
        let journey = journey()
        await toTheMachinePage(journey, goal: .desktop)
        journey.machine.desktopForm?.password = "secret"
        journey.machine.desktopForm?.passwordConfirmation = "secret"
        let windows = try #require(journey.machine.offers.first { $0.id == "windows" })

        await journey.machine.choose(windows)

        #expect(
            journey.machine.desktopForm?.template?.id == "windows" && journey.machine.desktopForm?.name == "Windows 11")
        #expect(journey.machine.desktopForm?.password == "secret")
        #expect(!journey.machine.canCreate, "Windows waits for its ISO")
    }

    @Test func agentsCreateTheTemplateForAgentsWithoutAPassword() async throws {
        defer { removeSuite() }
        let journey = journey()
        await toTheMachinePage(journey, goal: .agents)

        #expect(
            journey.machine.desktop == nil && journey.machine.agentsForm?.template?.id == MachineTemplate.agentLinuxID)
        #expect(journey.machine.agentsForm?.name == "agent-linux" && journey.machine.canCreate)
        await journey.primary()

        #expect(journey.machine.phase == .created)
        try await eventually(timeout: .seconds(3)) { item("agent-linux")?.isCreation == true }
        #expect(item("agent-linux")?.creation?.request.image == MachineTemplate.agentLinuxID)
        #expect(journey.finish == .agentsCreating)
    }

    // Debian's desktop shares the template's image, whose download the image cache shares: both start at once there too.
    @Test(arguments: [(MachineTemplate.ubuntuDesktopID, "Ubuntu"), ("debian-13-desktop", "Debian")])
    func bothMakesTheDesktopAndTheTemplateForAgentsAtOnce(desktop: String, name: String) async throws {
        defer { removeSuite() }
        let journey = journey()
        await toTheMachinePage(journey, goal: .both)
        await journey.machine.choose(try #require(journey.machine.offers.first { $0.id == desktop }))
        journey.machine.desktopForm?.password = "secret"
        journey.machine.desktopForm?.passwordConfirmation = "secret"
        #expect(journey.buttons.primary.action == .createMachines(2))

        await journey.primary()

        #expect(journey.machine.creations.map(\.name) == [name, "agent-linux"])
        let started = try await jobs.jobs().filter { $0.kind == .createMachine }.map(\.machine)
        #expect(Set(started) == [name, "agent-linux"])
        #expect(journey.page == .agents && journey.finish == .creating(name))
    }

    @Test func noRoomRefusesWithTheReasonAndStartsNothing() async throws {
        defer { removeSuite() }
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 1 << 20, free: 1 << 20))
        let journey = journey()
        await toTheMachinePage(journey, goal: .agents)

        await journey.primary()

        guard case .refused(let reason) = journey.machine.phase else {
            Issue.record("\(journey.machine.phase)")
            return
        }
        #expect(reason.code == "insufficientSpace" && journey.page == .machine)
        #expect(try await jobs.jobs().isEmpty)
        #expect(journey.buttons.primary.action == .createMachines(1))
    }

    @Test func createLaterSkipsTheMachine() async {
        defer { removeSuite() }
        let journey = journey()
        await toTheMachinePage(journey, goal: .desktop)

        await journey.secondary()

        #expect(journey.page == .finish && journey.finish == .noMachine)
    }

    @Test func aMacWithoutVirtualizationOffersOnlyCreateLater() async {
        let tests = WelcomeJourneyTests(
            host: HostCapacity(
                processorCount: 10, memorySize: 32 << 30, virtualization: HostCapacity.fake.virtualization,
                virtualizationIsSupported: false),
            service: .enabled)
        defer { tests.removeSuite() }
        let journey = tests.journey()
        await tests.toTheMachinePage(journey, goal: .desktop)

        #expect(journey.machine.phase == .unavailable(HostCapacity.virtualizationUnavailable))
        #expect(journey.buttons == WelcomeButtons(canGoBack: true, primary: WelcomeButton(.createLater)))
    }

    // Apple's newest is macOS 27, which a Mac on macOS 26.4 can't install: macOS stays chosen, Create waits.
    @Test func macOS27OnTheFloorCanBeChosenButNotCreated() async throws {
        let tests = WelcomeJourneyTests(host: .fakeOnTheFloor, service: .enabled)
        defer { tests.removeSuite() }
        let journey = tests.journey()
        await tests.toTheMachinePage(journey, goal: .desktop)
        let macOS = try #require(journey.machine.offers.first { $0.id == "macos" })
        #expect(macOS.availability == .waitingForApple)

        await journey.machine.choose(macOS)

        #expect(journey.machine.desktop?.availability == .needsMacOS(MacOSVersion(26, 6)))
        #expect(journey.machine.desktopForm?.latestRestoreImageNeedsMacOS != nil)
        #expect(!journey.machine.canCreate)
    }

    @Test func macOS27OnMacOS27AsksItsPassword() async throws {
        defer { removeSuite() }
        let journey = journey()
        await toTheMachinePage(journey, goal: .desktop)

        await journey.machine.choose(try #require(journey.machine.offers.first { $0.id == "macos" }))

        #expect(journey.machine.desktop?.availability == .ready && journey.machine.desktop?.asksPassword == true)
        #expect(journey.machine.desktopForm?.takesPassword == true)
    }

    @Test func appleWhoDoesNotAnswerIsAskedAgain() async throws {
        defer { removeSuite() }
        restoreImages.refuseLatest("The network is down.")
        let journey = journey()
        await toTheMachinePage(journey, goal: .desktop)
        await journey.machine.choose(try #require(journey.machine.offers.first { $0.id == "macos" }))
        #expect(journey.machine.appleDidNotAnswer)

        restoreImages.refuseLatest(nil)
        await journey.machine.askApple()

        #expect(!journey.machine.appleDidNotAnswer && journey.machine.desktop?.availability == .ready)
    }

    // New Machine opened from the page: its creation is the first machine, and a macOS one asks to notify.
    @Test func aCreationFromNewMachineIsAdopted() async throws {
        defer { removeSuite() }
        let journey = journey()
        await toTheMachinePage(journey, goal: .desktop)
        let creator = try #require(library.makeCreator(defaultUser: "me", availableKeys: []))
        creator.choose(id: "debian-13")
        await creator.estimateNow()
        let job = try #require(await creator.create())

        await journey.machine.adopt(job, from: creator)

        #expect(journey.machine.phase == .created && journey.machine.creations.map(\.name) == ["Debian"])
        #expect(journey.buttons.primary == WelcomeButton(.continue))
    }

    // With Both, the template for agents follows an adopted creation, or the status line says why it could not.
    @Test func bothSaysWhyTheTemplateForAgentsCouldNotFollowAnAdoptedCreation() async throws {
        defer { removeSuite() }
        let journey = journey()
        await toTheMachinePage(journey, goal: .both)
        let creator = try #require(library.makeCreator(defaultUser: "me", availableKeys: []))
        creator.choose(id: "debian-13")
        await creator.estimateNow()
        let job = try #require(await creator.create())
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 1 << 20, free: 1 << 20))

        await journey.machine.adopt(job, from: creator)

        #expect(journey.machine.creations.map(\.name) == ["Debian", "agent-linux"])
        guard case .failed(let reason)? = journey.machine.creations.last?.state else {
            Issue.record("\(journey.machine.creations)")
            return
        }
        #expect(reason.code == "insufficientSpace" && journey.machine.failure?.canResume == false)
        #expect(journey.buttons == WelcomeButtons(canGoBack: true, primary: WelcomeButton(.chooseAnotherSystem)))
    }

    // A creation that stopped, with its reason.
    func failedAgents(_ journey: WelcomeJourney) async throws -> FirstMachineStep.Creation {
        await images.setFailure(ServiceError.invalidInput("The server is gone."))
        await toTheMachinePage(journey, goal: .agents)
        await journey.primary()
        try await eventually(timeout: .seconds(3)) {
            if case .failed = journey.machine.creations.first?.state { true } else { false }
        }
        await images.setFailure(nil)
        return try #require(journey.machine.creations.first)
    }

    // The last page says why, with Try Again and Choose Another System in the bar in place of Done.
    @Test func aCreationThatStopsSaysWhyAndResumes() async throws {
        defer { removeSuite() }
        let running = Task { await library.run() }
        let journey = journey()
        _ = try await failedAgents(journey)
        await journey.primary()
        guard case .failed("agent-linux", _) = journey.finish else {
            Issue.record("\(journey.finish)")
            return
        }
        #expect(journey.page == .finish && journey.machine.failure?.canResume == true)
        #expect(journey.buttons.secondary == WelcomeButton(.chooseAnotherSystem))
        #expect(journey.buttons.primary == WelcomeButton(.tryAgain))

        await journey.primary()

        try await eventually(timeout: .seconds(3)) { journey.machine.creations.first?.isUnderWay == true }
        #expect(journey.finish == .agentsCreating && journey.buttons.primary == WelcomeButton(.done))
        running.cancel()
    }

    // VoiceOver hears of a creation's end that the person did not cause.
    @Test func aCreationThatStopsIsAnnounced() async throws {
        defer { removeSuite() }
        let running = Task { await library.run() }
        let journey = journey()
        let following = Task { await journey.run() }
        _ = try await failedAgents(journey)
        #expect(journey.notice?.announcement == .serviceOn)

        try await eventually(timeout: .seconds(3)) { clock.sleepers == 1 }
        clock.advance(by: .seconds(1))

        try await eventually(timeout: .seconds(3)) { journey.notice?.announcement == .creationFailed("agent-linux") }
        following.cancel()
        running.cancel()
    }

    // From the last page, Choose Another System goes back to page 3, whose Create returns there.
    @Test func anotherSystemDeletesTheStoppedCreationAndAsksAgain() async throws {
        defer { removeSuite() }
        let running = Task { await library.run() }
        let journey = journey()
        _ = try await failedAgents(journey)
        await journey.primary()
        #expect(journey.page == .finish)

        await journey.secondary()

        try await eventually(timeout: .seconds(3)) { item("agent-linux") == nil }
        #expect(journey.page == .machine && journey.machine.creations.isEmpty && journey.machine.phase == .choosing)
        #expect(journey.machine.agentsForm?.template?.id == MachineTemplate.agentLinuxID)
        await journey.primary()
        #expect(journey.page == .finish && journey.machine.creations.map(\.name) == ["agent-linux"])
        await journey.back()
        #expect(journey.page == .agents)
        running.cancel()
    }

    // A copy of the ISO that filled the volume needs the file again: Try Again waits for the page's Choose the File
    // and Resume…, whose file resumes it.
    @Test func aCreationWhoseFileWasCutResumesWithTheFileChosenAgain() async throws {
        defer { removeSuite() }
        let running = Task { await library.run() }
        let journey = journey()
        await toTheMachinePage(journey, goal: .desktop)
        await journey.machine.choose(try #require(journey.machine.offers.first { $0.id == "windows" }))
        journey.machine.desktopForm?.password = "secret"
        journey.machine.desktopForm?.passwordConfirmation = "secret"
        await journey.machine.chooseFile(try FakeHandedFiles.make(Data("ISO".utf8), named: "Win11_Arm64.iso"))
        try await eventually(timeout: .seconds(3)) { journey.machine.canCreate }
        await store.fillOnReceive("Macintosh HD")

        await journey.primary()

        try await eventually(timeout: .seconds(3)) { journey.machine.failure?.neededFile == .iso }
        let failure = try #require(journey.machine.failure)
        #expect(journey.page == .finish && failure.canResume)
        #expect(journey.buttons.primary == WelcomeButton(.tryAgain, isEnabled: false))
        #expect(journey.buttons.secondary == WelcomeButton(.chooseAnotherSystem))
        await store.fillOnReceive(nil)

        let iso = try FakeHandedFiles.make(Data("ISO".utf8), named: "Win11_Arm64.iso")
        await journey.machine.resume(
            failure, with: OpenedFile(name: "Win11_Arm64.iso", content: .installationFile(iso, .iso)))

        try await eventually(timeout: .seconds(3)) { journey.machine.creations.first?.isUnderWay == true }
        #expect(try await jobs.jobs().contains { $0.kind == .resumeCreation })
        for job in try await jobs.jobs() {
            try? await jobs.cancelJob(job.id)
        }
        running.cancel()
    }

    // With Both, a desktop made again while the template for agents goes on keeps the first line.
    @Test func aDesktopMadeAgainStaysTheFirstLine() async throws {
        defer { removeSuite() }
        let running = Task { await library.run() }
        let journey = journey()
        await toTheMachinePage(journey, goal: .both)
        await journey.machine.choose(try #require(journey.machine.offers.first { $0.id == "windows" }))
        journey.machine.desktopForm?.password = "secret"
        journey.machine.desktopForm?.passwordConfirmation = "secret"
        await journey.machine.chooseFile(try FakeHandedFiles.make(Data("ISO".utf8), named: "Win11_Arm64.iso"))
        try await eventually(timeout: .seconds(3)) { journey.machine.canCreate }
        await store.fillOnReceive("Macintosh HD")
        await journey.primary()
        try await eventually(timeout: .seconds(3)) { journey.machine.failure?.name == "Windows 11" }
        await store.fillOnReceive(nil)
        await journey.showFirstMachine()

        await journey.secondary()
        try await eventually(timeout: .seconds(3)) { item("Windows 11") == nil }
        #expect(journey.machine.desktop?.id == MachineTemplate.ubuntuDesktopID && journey.machine.count == 1)
        journey.machine.desktopForm?.password = "secret"
        journey.machine.desktopForm?.passwordConfirmation = "secret"
        await journey.primary()

        #expect(journey.machine.creations.map(\.name) == ["Ubuntu", "agent-linux"])
        for job in try await jobs.jobs() {
            try? await jobs.cancelJob(job.id)
        }
        running.cancel()
    }

    // MARK: - Account

    @Test func signInLaterPassesAndSigningInSaysSo() async {
        defer { removeSuite() }
        control.set(.enabled)
        let later = journey(account: account())
        await later.begin()
        await later.primary()
        await later.secondary()
        #expect(later.page == .account && later.buttons.secondary == WelcomeButton(.signInLater))
        await later.secondary()
        #expect(later.page == .finish)

        let signing = journey(account: account())
        await signing.begin()
        await signing.primary()
        await signing.secondary()
        await signing.primary()
        #expect(signing.account?.state == .signedIn && signing.notice?.announcement == .signedIn)
        #expect(signing.account?.model.entitlement == .pro())
        #expect(signing.buttons.primary == WelcomeButton(.continue))
    }

    @Test func aFreeSignInAClosedPageAndAFailure() async {
        defer { removeSuite() }
        control.set(.enabled)
        let free = journey(
            account: account(
                FakeAccountService(
                    signedInEntitlement: .free(.account, lapse: .macLimit(holders: ["Studio", "Build Mac", "Home"])))))
        await free.begin()
        await free.primary()
        await free.secondary()
        await free.primary()
        #expect(free.account?.state == .signedIn && free.account?.model.entitlement?.edition == .free)

        let closed = journey(account: account(answer: .failure(.cancelled)))
        await closed.begin()
        await closed.primary()
        await closed.secondary()
        await closed.primary()
        #expect(closed.account?.state == .asking && closed.buttons.primary == WelcomeButton(.signIn))

        let failing = journey(account: account(answer: .failure(.failed("the page did not open"))))
        await failing.begin()
        await failing.primary()
        await failing.secondary()
        await failing.primary()
        #expect(failing.account?.state == .failed && failing.buttons.primary == WelcomeButton(.tryAgain))
        #expect(failing.buttons.secondary == WelcomeButton(.signInLater))
    }

    // MARK: - Reports, updates, agents

    // Sparkle checks once the page that says so shows, unless the person chose.
    @Test func updateChecksTurnOnAtTheReportsPage() async {
        defer { removeSuite() }
        control.set(.enabled)
        let sparkle = FakeSparkleUpdater()
        let updates = SoftwareUpdater(sparkle: sparkle, channel: nil, suite: suite)
        let journey = journey(reports: reports(), updates: updates)
        await journey.begin()
        #expect(!sparkle.automaticallyChecksForUpdates)

        await journey.primary()
        await journey.secondary()

        #expect(journey.page == .reports && sparkle.automaticallyChecksForUpdates)
    }

    @Test func connectingAnAgentLetsThePersonOnAndAsksToNotifyOnce() async throws {
        defer { removeSuite() }
        control.set(.enabled)
        clients.install("zed")
        clients.install("cursor")
        let journey = journey()
        await journey.begin()
        await journey.primary()
        await journey.secondary()
        #expect(journey.page == .agents && !journey.agents.canContinue)
        #expect(journey.buttons.primary == WelcomeButton(.continue, isEnabled: false))

        await journey.agents.connect(try #require(journey.agents.found.first))
        await agentApps.apply()
        await journey.agents.connect(try #require(journey.agents.found.last))
        await agentApps.apply()

        #expect(journey.agents.canContinue && journey.agents.connected.count == 2)
        try await eventually(timeout: .seconds(3)) { outside.notificationAsks == 1 }
        await journey.primary()
        #expect(journey.tryIt == WelcomeJourney.TryIt(agent: "Zed", prompt: .runInNewMachine))
    }

    // MARK: - Leaving

    // The desktop's request asks osmatesd to start it once made, so a quit before then loses nothing (ADR-0233).
    @Test func doneFinishesAndTheDesktopsRequestCarriesItsStart() async throws {
        defer { removeSuite() }
        let journey = journey()
        await toTheMachinePage(journey, goal: .desktop)
        journey.machine.desktopForm?.password = "secret"
        journey.machine.desktopForm?.passwordConfirmation = "secret"
        await journey.primary()
        #expect(!WelcomeRecord(suite: suite).isFinished)
        try await eventually(timeout: .seconds(3)) { item("Ubuntu")?.isCreation == true }
        #expect(item("Ubuntu")?.creation?.request.start == CreationStart())

        let exit = await journey.primary()

        #expect(exit == WelcomeJourney.Exit(selection: "Ubuntu"))
        #expect(WelcomeRecord(suite: suite).isFinished)
    }

    // osmatesd starts a desktop once made, also while the welcome shows; its window stays behind the welcome's page
    // until the window goes, which is finishing later.
    @Test func aDesktopStartsOnceReadyAndItsWindowWaitsForTheClose() async throws {
        defer { removeSuite() }
        activation.isActive = true
        let running = Task { await library.run() }
        let journey = journey()
        await toTheMachinePage(journey, goal: .desktop)
        let creator = try #require(library.makeCreator(defaultUser: "me", availableKeys: []))
        creator.choose(id: "debian-13")
        await creator.estimateNow()
        var request = try #require(creator.request)
        request.display = DisplaySpec(width: 1280, height: 800)
        #expect(request.start == CreationStart())
        await images.holdRequests()
        await journey.machine.adopt(try await jobs.startJob(.createMachine(request)), from: creator)
        try await eventually(timeout: .seconds(3)) { item("Debian")?.isCreation == true }
        await images.release()
        try await eventually(timeout: .seconds(3)) { launcher.launched.count == 1 }
        let debian = try #require(item("Debian"))
        _ = try await supervisor.checkIn(debian.id, worker: 7, control: machineControl)
        try await supervisor.report(.running, detail: nil, for: debian.id)
        try await eventually(timeout: .seconds(3)) { item("Debian")?.state == .running }
        try await Task.sleep(for: .milliseconds(100))
        #expect(journey.finish == .ready("Debian"))
        #expect(activation.broughtForward.isEmpty, "nothing covers the welcome's page")

        let exit = await journey.closed()

        #expect(exit.selection == "Debian" && WelcomeRecord(suite: suite).isFinished)
        try await eventually(timeout: .seconds(3)) {
            activation.broughtForward == [LibraryModel.WindowRequest(machine: debian.id, worker: 7)]
        }
        running.cancel()
    }

    @Test func aQuitLeavesTheWelcomeToTheNextLaunch() async {
        defer { removeSuite() }
        let journey = journey()
        await toTheMachinePage(journey, goal: .desktop)

        #expect(!WelcomeRecord(suite: suite).isFinished)
        let next = self.journey()
        await next.begin()
        #expect(next.page == .start && next.goal == .desktop)
    }

    // Help's walk-through and Get Started… write nothing new as they close; a profile or argument keeps the finish.
    @Test func helpAndGetStartedCloseWithoutWritingTheFinish() async {
        defer { removeSuite() }
        control.set(.enabled)
        for opening in [WelcomeJourney.Opening.help, .emptyLibrary] {
            let journey = journey(opening)
            await journey.begin()

            _ = await journey.closed()

            #expect(!WelcomeRecord(suite: suite).isFinished, "\(opening)")
        }
    }

    @Test func theRecordKeepsTheFinishAndTheGoal() {
        defer { removeSuite() }
        let record = WelcomeRecord(suite: suite)
        #expect(!record.isFinished && record.goal == nil)

        record.markFinished()
        record.remember(.both)

        #expect(UserDefaults(suiteName: suite)?.bool(forKey: "WelcomeFinished") == true)
        #expect(WelcomeRecord(suite: suite).goal == .both)
    }
}
