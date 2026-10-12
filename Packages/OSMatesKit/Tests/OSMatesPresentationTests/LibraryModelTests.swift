import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1))) struct LibraryModelTests {
    let launcher = FakeWorkerLauncher()
    let store = FakeMachineStore()
    let images = FakeImageProvider()
    let control = FakeMachineControl(display: DisplaySpec(width: 1280, height: 800))
    let library: MachineLibrary
    let supervisor: VirtualMachineSupervisor
    let jobs: JobQueue
    let service: ForwardingService
    let reconnections: AsyncStream<Void>
    let reconnect: AsyncStream<Void>.Continuation

    init() {
        library = .fake(store: store, images: images)
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: library, processes: FakeProcessMonitor(),
            processIdentifier: 1, version: "1", startedAt: Date(timeIntervalSince1970: 1000))
        jobs = JobQueue(
            service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem(),
            progressInterval: .milliseconds(10))
        service = ForwardingService(supervisor)
        (reconnections, reconnect) = AsyncStream.makeStream(of: Void.self)
    }

    func makeModel() -> LibraryModel {
        LibraryModel(
            service: service, jobs: jobs, reconnections: reconnections,
            timing: LibraryModel.Timing(
                eventWait: .milliseconds(200), creationPoll: .milliseconds(20), thumbnailPoll: .milliseconds(20),
                retry: .milliseconds(20)))
    }

    // Runs the model until the test ends.
    func run(_ model: LibraryModel) async throws -> Task<Void, Never> {
        let running = Task { await model.run() }
        try await until { model.isLoaded }
        return running
    }

    func until(_ condition: @MainActor () async throws -> Bool) async throws {
        for _ in 0..<300 where !(try await condition()) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    func request(_ name: String, display: DisplaySpec? = nil) -> MachineRequest {
        MachineRequest(
            name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, display: display)
    }

    func machine(_ name: String, display: DisplaySpec? = nil) async throws -> MachineConfiguration {
        try await supervisor.createMachine(request(name, display: display))
    }

    func runMachine(_ machine: MachineConfiguration, worker: Int32 = 7) async throws {
        _ = try await supervisor.startMachine(named: machine.name)
        _ = try await supervisor.checkIn(machine.id, worker: worker, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
    }

    func item(_ model: LibraryModel, _ name: String) -> LibraryEntry? {
        model.items.first { $0.name == name }
    }

    @Test func listsTheListingsMachinesCreationsAndSpecMachines() async throws {
        _ = try await machine("dev")
        _ = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        await images.holdRequests()
        let creating = Task { try await supervisor.createMachine(request("dl")) }
        let spec = VirtualMachineSpec(
            name: "spec", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/guest/Image"), commandLine: "")))
        _ = try await supervisor.start(spec)
        let model = makeModel()
        let running = try await run(model)

        try await until { model.items.map(\.name) == ["desk", "dev", "dl", "spec"] }
        #expect(item(model, "dev")?.state == .stopped && item(model, "dev")?.systemTitle == "Debian 13 (trixie)")
        #expect(item(model, "desk")?.hasDisplay == true && item(model, "dev")?.hasDisplay == false)
        #expect(item(model, "dl")?.isCreation == true && item(model, "dl")?.canCancel == true)
        #expect(item(model, "spec")?.isInLibrary == false && item(model, "spec")?.state == .starting)
        running.cancel()
        await images.release()
        _ = try await creating.value
    }

    @Test func followsAStateChangeWithinOneEvent() async throws {
        let dev = try await machine("dev")
        let model = makeModel()
        let running = try await run(model)
        let listings = service.calls("library")

        try await runMachine(dev)

        try await until { item(model, "dev")?.state == .running }
        #expect(service.calls("library") <= listings + 3, "one listing for each batch of events")
        running.cancel()
    }

    @Test func showsAMachineAnotherClientCreated() async throws {
        let model = makeModel()
        let running = try await run(model)

        _ = try await machine("dev")

        try await until { item(model, "dev")?.state == .stopped }
        running.cancel()
    }

    @Test func showsACreationAnotherClientStarted() async throws {
        let model = makeModel()
        let running = try await run(model)
        await images.holdRequests()

        let job = try await jobs.startJob(.createMachine(request("dev")))

        try await until { item(model, "dev")?.state == .creating(.downloading(received: 0, total: 100), job: job.id) }
        #expect(item(model, "dev")?.progress?.fraction == 0)
        await images.release()
        try await until { item(model, "dev")?.state == .stopped }
        running.cancel()
    }

    @Test func dropsADeletedMachine() async throws {
        _ = try await machine("dev")
        let model = makeModel()
        let running = try await run(model)
        try await until { item(model, "dev") != nil }

        try await supervisor.deleteMachine(named: "dev")

        try await until { model.items.isEmpty }
        running.cancel()
    }

    @Test func reloadsWhenTheConnectionIsInterrupted() async throws {
        let model = makeModel()
        let running = try await run(model)
        // A machine osmatesd tells no one of, as when a restarted one finds it.
        let quiet = MachineConfiguration(
            name: "quiet", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "dat"))
        try await store.update(quiet)

        reconnect.yield()

        try await until { item(model, "quiet") != nil }
        running.cancel()
    }

    @Test func reloadsWhenTheDaemonRestarts() async throws {
        let model = makeModel()
        let running = try await run(model)
        let quiet = MachineConfiguration(
            name: "quiet", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "dat"))
        try await store.update(quiet)

        service.restart(
            as: VirtualMachineSupervisor(
                networks: FakeNetworkProvider(), launcher: launcher, library: library,
                processes: FakeProcessMonitor(), processIdentifier: 2, version: "1",
                startedAt: Date(timeIntervalSince1970: 2000)))

        try await until { item(model, "quiet") != nil && model.status?.processIdentifier == 2 }
        running.cancel()
    }

    @Test func searchMatchesNameSystemAndState() async throws {
        let desk = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        _ = try await machine("dev")
        try await runMachine(desk)
        let model = makeModel()
        let running = try await run(model)
        try await until { model.items.count == 2 }

        // The words the app shows for a state, which a search matches.
        let words = { (item: LibraryEntry) in item.state == .running ? "Running" : "Switched Off" }
        model.searchText = "deb"
        #expect(model.filteredItems(statusText: words).map(\.name) == ["desk", "dev"])
        model.searchText = "running"
        #expect(model.filteredItems(statusText: words).map(\.name) == ["desk"])
        model.searchText = "dev switched"
        #expect(model.filteredItems(statusText: words).map(\.name) == ["dev"])
        model.searchText = "stopped"
        #expect(model.filteredItems(statusText: words).isEmpty, "only the words the app shows")
        model.searchText = "windows"
        #expect(model.filteredItems(statusText: words).isEmpty)
        running.cancel()
    }

    // A creation's row shows its step, such as Installing Windows, rather than a state.
    @Test func searchMatchesACreationsStep() async throws {
        let model = makeModel()
        let running = try await run(model)
        await images.holdRequests()
        _ = try await jobs.startJob(.createMachine(request("dl")))
        try await until { item(model, "dl")?.progress?.phase == .downloading }

        let words = { (item: LibraryEntry) in item.progress?.phase == .downloading ? "Downloading" : "Creating" }
        model.searchText = "download"
        #expect(model.filteredItems(statusText: words).map(\.name) == ["dl"])
        model.searchText = "creating"
        #expect(model.filteredItems(statusText: words).isEmpty)
        running.cancel()
        await images.release()
    }

    @Test func startAndShutDownCallTheService() async throws {
        let dev = try await machine("dev")
        let model = makeModel()
        let running = try await run(model)

        await model.start(try #require(item(model, "dev")))
        #expect(launcher.launched == [dev.id])
        _ = try await supervisor.checkIn(dev.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: dev.id)
        try await until { item(model, "dev")?.canShutDown == true }

        await model.shutDown(try #require(item(model, "dev")))

        #expect(launcher.terminated == [7])
        try await until { item(model, "dev")?.state == .stopping }
        running.cancel()
    }

    @Test func returnStartsAStoppedMachineAndShowsARunningOne() async throws {
        let desk = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        let model = makeModel()
        let running = try await run(model)

        await model.performPrimaryAction(on: try #require(item(model, "desk")))
        #expect(launcher.launched == [desk.id])
        _ = try await supervisor.checkIn(desk.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: desk.id)

        // The window of a machine started here comes forward once it runs.
        try await until { model.windowRequest == LibraryModel.WindowRequest(machine: desk.id, worker: 7) }
        model.windowShown()
        #expect(model.windowRequest == nil)

        await model.performPrimaryAction(on: try #require(item(model, "desk")))
        #expect(model.windowRequest == LibraryModel.WindowRequest(machine: desk.id, worker: 7))
        running.cancel()
    }

    @Test func showWindowNeedsADisplay() async throws {
        let dev = try await machine("dev")
        try await runMachine(dev)
        let model = makeModel()
        let running = try await run(model)
        let item = try #require(item(model, "dev"))

        #expect(item.state == .running && !item.canShowWindow && item.primaryAction == nil)
        model.showWindow(of: item)
        #expect(model.windowRequest == nil)
        running.cancel()
    }

    @Test func deleteIsOfferedForStoppedFailedAndInterrupted() async throws {
        _ = try await machine("stopped")
        let up = try await machine("up")
        try await runMachine(up)
        let down = try await machine("down")
        try await runMachine(down, worker: 8)
        try await supervisor.report(.failed, detail: "It broke.", for: down.id)
        await store.record(MachineCreation(request: request("cut")))
        let model = makeModel()
        let running = try await run(model)

        #expect(item(model, "stopped")?.canDelete == true)
        #expect(item(model, "up")?.canDelete == false)
        #expect(item(model, "down")?.canDelete == true && item(model, "down")?.state == .failed("It broke."))
        #expect(item(model, "cut")?.canDelete == true && item(model, "cut")?.canResume == true)

        await model.delete(try #require(item(model, "cut")))
        await model.delete(try #require(item(model, "stopped")))
        await model.delete(try #require(item(model, "up")))

        #expect(model.items.map(\.name) == ["down", "up"])
        #expect(try await library.creations().isEmpty)
        running.cancel()
    }

    @Test func serviceErrorsBecomeAlerts() async throws {
        _ = try await machine("dev")
        let model = makeModel()
        let running = try await run(model)
        launcher.fail(with: TestFailure())

        await model.start(try #require(item(model, "dev")))

        let failure = try #require(model.failure)
        #expect(failure.action == .start && failure.machine == "dev")
        #expect(failure.error as? ServiceError == ServiceError.launchFailed("simulated failure"))
        running.cancel()
    }

    // osmatesd refuses a creation without space before it records anything; only its job says so.
    @Test func reportsACreationRefusedForSpace() async throws {
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 1 << 20))
        let model = makeModel()
        let running = try await run(model)

        await model.creationStarted(try await jobs.startJob(.createMachine(request("dev"))))

        try await until { model.failure != nil }
        let failure = try #require(model.failure)
        #expect(failure.action == .create && failure.machine == "dev")
        #expect((failure.error as? ServiceFailure)?.description.hasPrefix("Macintosh HD has ") == true)
        #expect(model.items.isEmpty && model.selection == nil)
        running.cancel()
    }

    @Test func reportsAResumeRefusedForSpace() async throws {
        await store.record(MachineCreation(request: request("cut"), failure: "The network went away."))
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 1 << 20))
        let model = makeModel()
        let running = try await run(model)

        await model.resume(try #require(item(model, "cut")))

        try await until { model.failure != nil }
        #expect(model.failure?.action == .resume && model.failure?.machine == "cut")
        #expect(item(model, "cut")?.state == .interrupted(.failed("The network went away.")))
        running.cancel()
    }

    @Test func fetchesThumbnailsOnlyWhileActiveForMachinesWithADisplay() async throws {
        let desk = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        let dev = try await machine("dev")
        try await runMachine(desk)
        try await runMachine(dev, worker: 8)
        let model = makeModel()
        let running = try await run(model)

        try await Task.sleep(for: .milliseconds(100))
        #expect(control.screenshotSizes.isEmpty && model.thumbnails.isEmpty)

        model.isActive = true

        try await until { model.thumbnails[desk.id] != nil }
        #expect(model.thumbnails[dev.id] == nil)
        #expect(control.screenshotSizes.allSatisfy { $0 == MachineThumbnail.maximumPixelSize })
        running.cancel()
    }

    // The agent connects seconds after the machine runs, which only its event tells.
    @Test func showsTheSelectedMachinesAgentOnceItConnects() async throws {
        let dev = try await machine("dev")
        control.reportedAgentStatus = GuestAgentStatus(problem: "Cannot connect to the guest agent.")
        try await runMachine(dev)
        let model = makeModel()
        let running = try await run(model)
        model.selection = dev.id
        try await until { model.selectedInfo?.agent?.problem != nil }

        control.reportedAgentStatus = nil
        try await supervisor.record(.agentConnected(agent: "0.2.0 (c4a0547e)"), for: dev.id)

        try await until { model.selectedInfo?.agent?.guest?.addresses.isEmpty == false }
        #expect(model.selectedInfo?.status.id == dev.id)
        running.cancel()
    }

    // No event says that the guest got an address.
    @Test func asksForTheSelectedMachinesGuestWhileTheWindowIsActive() async throws {
        let dev = try await machine("dev")
        let identity = FakeGuestAgent.identity()
        let guest = GuestInfo(hostname: "dev", operatingSystem: "Debian", kernel: "6.12", addresses: [])
        control.reportedAgentStatus = GuestAgentStatus(identity: identity, guest: guest)
        try await runMachine(dev)
        let model = makeModel()
        let running = try await run(model)
        model.selection = dev.id
        try await until { model.selectedInfo?.agent?.guest != nil }

        var addressed = guest
        addressed.addresses = [GuestAddress(interface: "enp0s1", address: "192.168.64.3")]
        control.reportedAgentStatus = GuestAgentStatus(identity: identity, guest: addressed)
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.selectedInfo?.agent?.guest?.addresses.isEmpty == true, "not asked while inactive")

        model.isActive = true

        try await until { model.selectedInfo?.agent?.guest?.addresses.map(\.address) == ["192.168.64.3"] }
        running.cancel()
    }

    @Test func dropsTheGuestOfAnotherSelection() async throws {
        let dev = try await machine("dev")
        let other = try await machine("other")
        try await runMachine(dev)
        let model = makeModel()
        let running = try await run(model)
        model.selection = dev.id
        try await until { model.selectedInfo?.agent != nil }

        model.selection = other.id

        #expect(model.selectedInfo == nil)
        try await until { model.selectedInfo?.status.id == other.id }
        #expect(model.selectedInfo?.agent == nil)
        running.cancel()
    }

    @Test func keepsTheSelectionWhenACreationFinishes() async throws {
        let model = makeModel()
        let running = try await run(model)
        await images.holdRequests()
        _ = try await jobs.startJob(.createMachine(request("dev")))
        try await until { item(model, "dev")?.isCreation == true }
        let id = try #require(item(model, "dev")?.id)
        model.selection = id

        await images.release()

        try await until { item(model, "dev")?.state == .stopped }
        #expect(model.selection == id && model.selectedItem?.isCreation == false)
        running.cancel()
    }

    @Test func cancellingACreationGivesItsNameBack() async throws {
        let model = makeModel()
        let running = try await run(model)
        await images.holdRequests()
        _ = try await jobs.startJob(.createMachine(request("dev")))
        try await until { item(model, "dev")?.canCancel == true }

        await model.cancel(try #require(item(model, "dev")))

        try await until { model.items.isEmpty }
        #expect(await images.cancelledDownloads == 1)
        running.cancel()
    }
}

struct TestFailure: Error, CustomStringConvertible {
    var description = "simulated failure"
}
