import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0106: the welcome's presentation, its first machine before and at the click, and Sparkle's setting.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct WelcomeModelTests {
    final class Checks {
        var isOn = false
        var chosen = false
        var writes: [Bool] = []
    }

    let store = FakeMachineStore()
    let images = FakeImageProvider()
    let launcher = FakeWorkerLauncher()
    let supervisor: VirtualMachineSupervisor
    let jobs: JobQueue
    let service: ForwardingService
    let library: LibraryModel
    let suite = "com.osmates.tests.welcome.\(UUID().uuidString)"
    let keys = ["ssh-ed25519 AAAA dat@mac"]

    init() {
        self.init(host: .fake)
    }

    init(host: HostCapacity) {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher,
            library: .fake(store: store, images: images, host: host), hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(
                workerExit: .milliseconds(200), powerOffTimeout: .milliseconds(100),
                forceQuitTimeout: .milliseconds(100)))
        jobs = JobQueue(
            service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem(),
            progressInterval: .milliseconds(10))
        service = ForwardingService(supervisor)
        library = LibraryModel(
            service: service, jobs: jobs, reconnections: AsyncStream { _ in }, ssh: SSHRecorder().setup(),
            timing: LibraryModel.Timing(
                eventWait: .milliseconds(200), creationPoll: .milliseconds(20), thumbnailPoll: .milliseconds(20),
                retry: .milliseconds(20)))
    }

    func registration(_ control: FakeLaunchAgentControl = FakeLaunchAgentControl(), readOnly: Bool = false)
        -> ServiceRegistration
    {
        ServiceRegistration(
            control: control, loginJob: FakeLaunchAgentControl(status: .notRegistered),
            remoteHelper: FakeLaunchAgentControl(status: .notRegistered), isOnReadOnlyVolume: readOnly,
            build: "build-1", openLoginItems: {}, whenRegistered: {})
    }

    func welcome(
        _ registration: ServiceRegistration? = nil, updates: WelcomeModel.UpdateChecks? = nil
    ) -> WelcomeModel {
        WelcomeModel(
            library: library, registration: registration ?? self.registration(),
            preference: WelcomePreference(suite: suite), defaultUser: "dat", availableKeys: { [keys] in keys },
            updates: updates)
    }

    func until(_ condition: @MainActor () async throws -> Bool) async throws {
        for _ in 0..<300 where !(try await condition()) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    func removeSuite() {
        UserDefaults().removePersistentDomain(forName: suite)
    }

    // MARK: - Presentation

    @Test func yieldsToAnotherSheetAndComesBackWithoutMarkingShown() {
        defer { removeSuite() }
        let welcome = welcome()

        #expect(welcome.isPresented(blocked: false))
        #expect(!welcome.isPresented(blocked: true))
        #expect(WelcomePreference(suite: suite).isPending, "a hide is not the person's close")
        #expect(welcome.isPresented(blocked: false))
    }

    @Test func aCloseIsKeptAndHelpReopensItWithoutRegistering() {
        defer { removeSuite() }
        let control = FakeLaunchAgentControl(status: .enabled, registeredBuild: "build-1")
        let welcome = welcome(registration(control))

        welcome.close()
        #expect(!welcome.isPresented(blocked: false))
        #expect(!WelcomePreference(suite: suite).isPending)
        #expect(!self.welcome().isPresented(blocked: false), "the next launch shows none")

        welcome.reopen()
        welcome.appeared()
        #expect(welcome.isPresented(blocked: false))
        #expect(control.calls.isEmpty)
    }

    @Test func aCopyOnAReadOnlyVolumeWelcomesAgainFromApplications() {
        defer { removeSuite() }
        let welcome = welcome(registration(readOnly: true))

        welcome.close()

        #expect(!welcome.isPresented(blocked: false))
        #expect(WelcomePreference(suite: suite).isPending)
    }

    // Design 2.5: the first run's own registration shows no service part; a problem or an undone registration does.
    @Test func showsTheServiceOnlyWhenItNeedsThePerson() {
        defer { removeSuite() }
        #expect(!welcome(registration(FakeLaunchAgentControl(status: .enabled))).showsService)
        #expect(welcome(registration(FakeLaunchAgentControl(status: .requiresApproval))).showsService)
        #expect(welcome(registration(readOnly: true)).showsService)
        #expect(
            welcome(registration(FakeLaunchAgentControl(status: .notRegistered, registeredBuild: "x"))).showsService)
    }

    @Test func anotherSystemWaitsForTheService() async {
        defer { removeSuite() }
        let welcome = welcome()
        #expect(!welcome.canChooseAnotherSystem)

        #expect(await library.load())

        #expect(welcome.canChooseAnotherSystem)
    }

    // MARK: - The first machine before the click

    @Test func waitsForTheServiceThenOffersDebianWithItsOwnFigures() async throws {
        defer { removeSuite() }
        let welcome = welcome()
        #expect(welcome.firstMachine == .waitingForService)

        #expect(await library.load())

        guard case .offer(let name, let template) = welcome.firstMachine else {
            Issue.record("\(welcome.firstMachine)")
            return
        }
        #expect(name == "debian" && template.id == GuestImage.defaultID)
        #expect(template.defaults == MachineResources(cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30))
        #expect(template.downloadSize == 289 << 20 && template.unpackedSize == 1120 << 20)
        #expect(service.calls("storageEstimate") == 0 && service.calls("latestRestoreImage") == 0)
    }

    @Test func numbersTheNamePastATakenOne() async throws {
        defer { removeSuite() }
        _ = try await supervisor.createMachine(
            MachineRequest(name: "debian", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let welcome = welcome()

        #expect(await library.load())

        #expect(welcome.firstMachine.offeredName == "debian-2")
        #expect(!welcome.createsByDefault)
    }

    @Test func aServiceProblemComesFirst() async throws {
        defer { removeSuite() }
        #expect(await library.load())

        let waiting = welcome(registration(FakeLaunchAgentControl(status: .requiresApproval)))
        #expect(waiting.firstMachine == .serviceProblem)

        let readOnly = welcome(registration(FakeLaunchAgentControl(status: .enabled), readOnly: true))
        #expect(readOnly.firstMachine == .serviceProblem)

        let unregistered = welcome(registration(FakeLaunchAgentControl(status: .notRegistered, registeredBuild: "x")))
        #expect(unregistered.firstMachine == .waitingForService)
    }

    @Test func aMacWithoutVirtualizationOffersNone() async throws {
        let tests = WelcomeModelTests(
            host: HostCapacity(
                processorCount: 10, memorySize: 32 << 30, virtualization: HostCapacity.fake.virtualization,
                virtualizationIsSupported: false))
        defer { tests.removeSuite() }
        let welcome = tests.welcome()

        #expect(await tests.library.load())

        #expect(welcome.firstMachine == .unavailable(HostCapacity.virtualizationUnavailable))
        #expect(await !welcome.createFirstMachine())
    }

    // MARK: - The click

    @Test func oneClickSizesCreatesMarksAndCloses() async throws {
        defer { removeSuite() }
        let running = Task { await library.run() }
        try await until { library.isLoaded }
        await images.holdRequests()
        let welcome = welcome()
        #expect(welcome.createsByDefault)

        #expect(await welcome.createFirstMachine())

        #expect(service.calls("storageEstimate") == 1, "one size request, without the form's rest")
        #expect(!welcome.isPresented(blocked: false) && !WelcomePreference(suite: suite).isPending)
        #expect(library.startsWhenCreated("debian"))
        let created = try await jobs.jobs().filter { $0.kind == .createMachine }
        #expect(created.map(\.machine) == ["debian"])
        try await until { library.items.first { $0.name == "debian" }?.isCreation == true }
        let request = try #require(library.items.first { $0.name == "debian" }?.creation?.request)
        #expect(request.image == "debian-13" && request.display == nil)
        #expect(request.cpuCount == 4 && request.memorySize == 4 << 30 && request.diskSize == 32 << 30)
        #expect(request.user == "dat" && request.authorizedKeys == keys)
        #expect(library.selectedItem?.name == "debian")
        await images.release()
        running.cancel()
    }

    @Test func noRoomStartsNothingAndKeepsTheSheetWithTheReason() async throws {
        defer { removeSuite() }
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 1 << 20, free: 1 << 20))
        #expect(await library.load())
        let welcome = welcome()

        #expect(await !welcome.createFirstMachine())

        #expect(try await jobs.jobs().isEmpty)
        #expect(welcome.isPresented(blocked: false) && WelcomePreference(suite: suite).isPending)
        #expect(welcome.refusal?.code == "insufficientSpace")
        #expect(welcome.refusal?.problem.description.contains("Macintosh HD") == true)
        #expect(!library.startsWhenCreated("debian"))
    }

    // ⌘N or Collect Diagnostics… while the room is measured: the person's close ends the click before any job.
    @Test func aCloseWhileTheRoomIsMeasuredCreatesNothing() async throws {
        defer { removeSuite() }
        #expect(await library.load())
        await images.holdSizes()
        let welcome = welcome()

        let click = Task { await welcome.createFirstMachine() }
        try await until { await images.sizeQuestionsHeld == 1 }
        #expect(welcome.isCreating)
        welcome.close()
        await images.releaseSizes()

        #expect(await !click.value)
        #expect(try await jobs.jobs().isEmpty)
        #expect(!library.startsWhenCreated("debian") && library.selection == nil)
        #expect(welcome.refusal == nil && !welcome.isCreating && !welcome.isPresented(blocked: false))
    }

    // MARK: - Update checks

    @Test func aBuildWithoutSparkleHasNoSwitch() {
        defer { removeSuite() }
        let welcome = welcome()

        welcome.appeared()

        #expect(!welcome.updateChecksAvailable && !welcome.checksForUpdates)
    }

    @Test func turnsChecksOnOnceWhenNobodyChoseAndWritesTheSwitchAtOnce() {
        defer { removeSuite() }
        let checks = Checks()
        let updates = WelcomeModel.UpdateChecks(
            isOn: { checks.isOn },
            set: { on in
                checks.isOn = on
                checks.chosen = true
                checks.writes.append(on)
            },
            isUnchosen: { !checks.chosen })
        let welcome = welcome(updates: updates)

        welcome.appeared()
        #expect(checks.writes == [true] && welcome.checksForUpdates)
        welcome.checksForUpdates = false
        #expect(checks.writes == [true, false])
        welcome.appeared()
        #expect(checks.writes == [true, false], "the person's choice stays")
    }

    @Test func leavesAChoiceAlone() {
        defer { removeSuite() }
        let checks = Checks()
        checks.chosen = true
        let welcome = welcome(
            updates: WelcomeModel.UpdateChecks(
                isOn: { checks.isOn }, set: { checks.writes.append($0) }, isUnchosen: { !checks.chosen }))

        welcome.appeared()

        #expect(checks.writes.isEmpty && welcome.updateChecksAvailable)
    }

    // Help > Welcome to OSMates, which the library window takes once.
    @Test func helpAsksTheLibraryWindowOnce() {
        let requests = WindowRequests()
        #expect(!requests.takeWelcome())
        requests.requestWelcome()
        #expect(requests.welcome && requests.takeWelcome())
        #expect(!requests.welcome && !requests.takeWelcome())
    }
}

extension WelcomeModel.FirstMachine {
    var offeredName: String? {
        if case .offer(let name, _) = self { name } else { nil }
    }
}
