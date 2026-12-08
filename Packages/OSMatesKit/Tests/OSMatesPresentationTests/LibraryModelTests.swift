import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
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
    let ssh = SSHRecorder()
    let person = FakePersonSSHConfiguration()
    let processes = FakeProcessMonitor()
    let activation = ActivationRecorder()
    let exporter = FakeDiskExporter()

    // A cancelled or deleted creation's fake worker, which runs until told, is force-quit soon (ADR-0063).
    static let timing = VirtualMachineSupervisor.Timing(
        workerExit: .milliseconds(200), powerOffTimeout: .milliseconds(100), forceQuitTimeout: .milliseconds(100))

    init() {
        library = .fake(store: store, images: images, personSSH: person, exporter: exporter)
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: processes,
            processIdentifier: 1, version: "1", startedAt: Date(timeIntervalSince1970: 1000), timing: Self.timing)
        jobs = JobQueue(
            service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
        service = ForwardingService(supervisor)
        (reconnections, reconnect) = AsyncStream.makeStream(of: Void.self)
    }

    // With its window shown, which asks for the selection's details (ADR-0111).
    func makeModel(
        timing: LibraryModel.Timing = Self.modelTiming, importSources: (any ImportSources)? = nil,
        jobs: (any JobService)? = nil
    ) -> LibraryModel {
        let model = LibraryModel(
            service: service, jobs: jobs ?? self.jobs, reconnections: reconnections, ssh: ssh.setup(), timing: timing,
            activation: activation.activation, importSources: importSources)
        model.isShown = true
        return model
    }

    static let modelTiming = LibraryModel.Timing(
        eventWait: .milliseconds(200), creationPoll: .milliseconds(20), thumbnailPoll: .milliseconds(20),
        retry: .milliseconds(20))

    // Runs the model until the test ends. Its load takes turns on the main actor, which the target's other suites share.
    func run(_ model: LibraryModel) async throws -> Task<Void, Never> {
        let running = Task { await model.run() }
        try await observing { model.isLoaded }
        return running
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

        try await eventually(timeout: .seconds(3)) { model.items.map(\.name) == ["desk", "dev", "dl", "spec"] }
        #expect(item(model, "dev")?.state == .stopped && item(model, "dev")?.systemTitle == "Debian 13 (trixie)")
        #expect(item(model, "desk")?.hasDisplay == true && item(model, "dev")?.hasDisplay == false)
        #expect(item(model, "dl")?.isCreation == true && item(model, "dl")?.canCancel == true)
        #expect(item(model, "spec")?.isInLibrary == false && item(model, "spec")?.state == .starting)
        // Snapshots and Machine Settings are a library machine's windows (ADR-0079).
        #expect(item(model, "dev")?.hasLibraryWindows == true)
        #expect(item(model, "dl")?.hasLibraryWindows == false && item(model, "spec")?.hasLibraryWindows == false)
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

        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.state == .running }
        #expect(service.calls("library") <= listings + 3, "one listing for each batch of events")
        running.cancel()
    }

    @Test func showsAMachineAnotherClientCreated() async throws {
        let model = makeModel()
        let running = try await run(model)

        _ = try await machine("dev")

        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.state == .stopped }
        running.cancel()
    }

    @Test func showsACreationAnotherClientStarted() async throws {
        let model = makeModel()
        let running = try await run(model)
        await images.holdRequests()

        let job = try await jobs.startJob(.createMachine(request("dev")))

        try await eventually(timeout: .seconds(3)) {
            item(model, "dev")?.state == .creating(.downloading(received: 0, total: 100), job: job.id)
        }
        #expect(item(model, "dev")?.progress?.fraction == 0)
        await images.release()
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.state == .stopped }
        running.cancel()
    }

    @Test func dropsADeletedMachine() async throws {
        _ = try await machine("dev")
        let model = makeModel()
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { item(model, "dev") != nil }

        try await supervisor.deleteMachine(named: "dev")

        try await eventually(timeout: .seconds(3)) { model.items.isEmpty }
        running.cancel()
    }

    @Test func reloadsWhenTheConnectionIsInterrupted() async throws {
        let model = makeModel()
        let running = try await run(model)
        // A machine osmatesd tells no one of, as when a restarted one finds it.
        let quiet = MachineConfiguration(
            name: "quiet", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "me"))
        try await store.update(quiet)

        reconnect.yield()

        try await eventually(timeout: .seconds(3)) { item(model, "quiet") != nil }
        running.cancel()
    }

    @Test func reloadsWhenTheDaemonRestarts() async throws {
        let model = makeModel()
        let running = try await run(model)
        let quiet = MachineConfiguration(
            name: "quiet", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "me"))
        try await store.update(quiet)

        service.restart(
            as: VirtualMachineSupervisor(
                networks: FakeNetworkProvider(), launcher: launcher, library: library,
                hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 2, version: "1",
                startedAt: Date(timeIntervalSince1970: 2000), timing: Self.timing))

        try await eventually(timeout: .seconds(3)) {
            item(model, "quiet") != nil && model.status?.processIdentifier == 2
        }
        running.cancel()
    }

    @Test func searchMatchesNameSystemAndState() async throws {
        let desk = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        _ = try await machine("dev")
        try await runMachine(desk)
        let model = makeModel()
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { model.items.count == 2 }

        // The words the app shows for a state, which a search matches.
        model.rowWords.status = { $0.state == .running ? "Running" : "Switched Off" }
        model.searchText = "deb"
        #expect(model.visibleItems.map(\.name) == ["desk", "dev"])
        model.searchText = "running"
        #expect(model.visibleItems.map(\.name) == ["desk"])
        model.searchText = "dev switched"
        #expect(model.visibleItems.map(\.name) == ["dev"])
        model.searchText = "stopped"
        #expect(model.visibleItems.isEmpty, "only the words the app shows")
        model.searchText = "windows"
        #expect(model.visibleItems.isEmpty)
        running.cancel()
    }

    // A creation's row shows its step, such as Installing Windows, rather than a state.
    @Test func searchMatchesACreationsStep() async throws {
        let model = makeModel()
        let running = try await run(model)
        await images.holdRequests()
        _ = try await jobs.startJob(.createMachine(request("dl")))
        try await eventually(timeout: .seconds(3)) { item(model, "dl")?.progress?.phase == .downloading }

        model.rowWords.status = { $0.progress?.phase == .downloading ? "Downloading" : "Creating" }
        model.searchText = "download"
        #expect(model.visibleItems.map(\.name) == ["dl"])
        model.searchText = "creating"
        #expect(model.visibleItems.isEmpty)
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
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.canShutDown == true }

        await model.shutDown(try #require(item(model, "dev")))

        #expect(control.stopCount == 1)
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.state == .stopping }
        running.cancel()
    }

    // A machine that shuts down keeps its window and can be forced off; while Windows works it says so (ADR-0060).
    @Test func forcesTheStopOfAMachineThatShutsDown() async throws {
        let desk = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        try await runMachine(desk)
        let model = makeModel()
        let running = try await run(model)
        let wait = ShutdownWait(work: .installingUpdates, percent: 19, since: .now)

        try await supervisor.report(
            .stopping, detail: "Windows is installing updates", shutdownWait: wait, for: desk.id)
        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.waitsForWindows == true }
        let stopping = try #require(item(model, "desk"))
        #expect(stopping.canForceStop && stopping.canShowWindow && !stopping.canShutDown)
        #expect(stopping.shutdownWait == wait)

        await model.forceStop(stopping)

        #expect(control.powerOffCount == 1)
        #expect(service.calls("forceStop") == 1)
        running.cancel()
    }

    // As from the machine's window: Force Stop while it runs, is paused or shuts down, never while it starts.
    @Test func forcesTheStopOfARunningMachine() async throws {
        let desk = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        try await runMachine(desk)
        let model = makeModel()
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.state == .running }

        let item = try #require(item(model, "desk"))
        #expect(item.canForceStop && !item.waitsForWindows)
        await model.forceStop(item)

        #expect(control.powerOffCount == 1)
        #expect(service.calls("forceStop") == 1)
        running.cancel()
    }

    @Test func returnStartsAStoppedMachineAndShowsARunningOne() async throws {
        let desk = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        let model = makeModel()
        let running = try await run(model)

        activation.isActive = true
        await model.performPrimaryAction(on: try #require(item(model, "desk")))
        #expect(launcher.launched == [desk.id])
        _ = try await supervisor.checkIn(desk.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: desk.id)

        // The window of a machine started here comes forward once it runs, shown for the person (ADR-0074).
        let request = LibraryModel.WindowRequest(machine: desk.id, worker: 7)
        try await eventually(timeout: .seconds(3)) { activation.broughtForward == [request] }
        #expect(control.windowShows == 1)

        await model.performPrimaryAction(on: try #require(item(model, "desk")))
        #expect(activation.broughtForward == [request, request])
        #expect(control.windowShows == 2)
        running.cancel()
    }

    // ADR-0064: a Resume whose memory does not load leaves the machine suspended, and owes no window to a later run.
    @Test func aResumeThatStaysSuspendedShowsNoWindowLater() async throws {
        let desk = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        let suspension = Suspension(
            savedAt: .now, hostBuild: nil, bytes: 2 << 30, flushed: true, networkPath: .direct, discController: true)
        await store.suspend(desk.id, suspension)
        let model = makeModel()
        let running = try await run(model)
        activation.isActive = true

        await model.start(try #require(item(model, "desk")))
        _ = try await supervisor.checkIn(desk.id, worker: 7, control: control)
        try await supervisor.report(
            WorkerReport(
                .suspended, detail: "The saved memory did not load: the processor differs.", worker: 7,
                suspension: suspension),
            for: desk.id)
        launcher.exit(7)
        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.isSuspended == true }

        _ = try await supervisor.startMachine(named: "desk")
        _ = try await supervisor.checkIn(desk.id, worker: 8, control: control)
        try await supervisor.report(.running, detail: nil, for: desk.id)
        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.state == .running }
        try await Task.sleep(for: .milliseconds(100))

        #expect(
            activation.broughtForward.isEmpty && control.windowShows == 0, "a start from elsewhere shows no window")
        running.cancel()
    }

    // ADR-0074: osmatesd has the worker's window take the person's keys before OSMates yields activation to it.
    @Test func showWindowAsksOsmatesdFirst() async throws {
        let desk = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        try await runMachine(desk)
        let model = makeModel()
        let running = try await run(model)
        activation.isActive = true
        service.holdWindowShows()

        let show = Task { await model.showWindow(of: try #require(item(model, "desk"))) }
        try await eventually(timeout: .seconds(3)) { service.heldWindowShows == 1 }
        #expect(activation.broughtForward.isEmpty)
        service.releaseWindowShows()
        try await show.value

        #expect(control.windowShows == 1)
        #expect(activation.broughtForward == [LibraryModel.WindowRequest(machine: desk.id, worker: 7)])
        running.cancel()
    }

    // The person's Show Window that osmatesd refused is the library's alert, and no worker comes forward.
    @Test func aRefusedShowWindowIsTheLibrarysFailure() async throws {
        let desk = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        try await runMachine(desk)
        let model = makeModel()
        let running = try await run(model)
        activation.isActive = true
        service.refusesWindowShows = true

        await model.showWindow(of: try #require(item(model, "desk")))

        #expect(service.calls("showWindow") == 1 && control.windowShows == 0)
        #expect(activation.broughtForward.isEmpty)
        let failure = try #require(model.failure)
        #expect(failure.action == .showWindow && failure.machine == "desk")
        #expect(failure.error as? ServiceError == .workerNotReady(desk.id))
        #expect(model.selection == desk.id)
        running.cancel()
    }

    // The window of a start from here that osmatesd does not reach still comes forward and waits for a click
    // (ADR-0074 point 8); the start did what it was asked.
    @Test func aStartsWindowThatOsmatesdRefusesStillComesForward() async throws {
        let desk = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        let model = makeModel()
        let running = try await run(model)
        activation.isActive = true
        service.refusesWindowShows = true

        await model.start(try #require(item(model, "desk")))
        _ = try await supervisor.checkIn(desk.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: desk.id)

        try await eventually(timeout: .seconds(3)) {
            activation.broughtForward == [LibraryModel.WindowRequest(machine: desk.id, worker: 7)]
        }
        #expect(service.calls("showWindow") == 1 && control.windowShows == 0)
        #expect(model.failure == nil)
        running.cancel()
    }

    // A library window never takes the focus from another app (ADR-0047). The library's scene
    // stays active while another app is in use.
    @Test func startShowsTheWindowOnlyWhileActive() async throws {
        let desk = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        let model = makeModel()
        let running = try await run(model)
        model.isActive = true

        await model.start(try #require(item(model, "desk")))
        _ = try await supervisor.checkIn(desk.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: desk.id)
        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.state == .running }
        try await Task.sleep(for: .milliseconds(100))

        #expect(activation.broughtForward.isEmpty)
        #expect(control.windowShows == 0 && service.calls("showWindow") == 0)
        await model.showWindow(of: try #require(item(model, "desk")))
        #expect(activation.broughtForward.isEmpty, "Show Window too, while another app is in use")
        running.cancel()
    }

    @Test func showWindowNeedsADisplay() async throws {
        let dev = try await machine("dev")
        try await runMachine(dev)
        let model = makeModel()
        let running = try await run(model)
        let item = try #require(item(model, "dev"))

        #expect(item.state == .running && !item.canShowWindow && item.primaryAction == .openTerminal)
        activation.isActive = true
        await model.showWindow(of: item)
        #expect(activation.broughtForward.isEmpty)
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
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 1 << 20, free: 1 << 20))
        let model = makeModel()
        let running = try await run(model)

        await model.creationStarted(try await jobs.startJob(.createMachine(request("dev"))))

        try await eventually(timeout: .seconds(3)) { model.failure != nil }
        let failure = try #require(model.failure)
        #expect(failure.action == .create && failure.machine == "dev")
        #expect((failure.error as? ServiceFailure)?.description.hasPrefix("Macintosh HD has ") == true)
        #expect(model.items.isEmpty && model.selection == nil)
        #expect(model.refusedCreations["dev"]?.code == "insufficientSpace", "the welcome shows it")
        running.cancel()
    }

    @Test func reportsAResumeRefusedForSpace() async throws {
        let away = Explanation(problem: "The network went away.")
        await store.record(MachineCreation(request: request("cut"), failure: away))
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 1 << 20, free: 1 << 20))
        let model = makeModel()
        let running = try await run(model)

        await model.resume(try #require(item(model, "cut")))

        try await eventually(timeout: .seconds(3)) { model.failure != nil }
        #expect(model.failure?.action == .resume && model.failure?.machine == "cut")
        #expect(item(model, "cut")?.state == .interrupted(.failed(away)))
        running.cancel()
    }

    // What a creation's open panel and the drop on its detail take once its copy was cut (ADR-0122).
    @Test func neededFileKind() async throws {
        let files = [
            ("win", WindowsInstallation.catalogID, "Win11_Arm64.iso"), ("mac", RestoreImage.catalogID, "Mac.ipsw"),
            ("img", MachineTemplate.linuxImage.id, "debian.qcow2"),
        ]
        for (name, image, file) in files {
            let request = MachineRequest(
                name: name, image: image, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
                installationFileName: file)
            await store.record(
                MachineCreation(
                    request: request, phase: .copy, installationFile: InstallationFileRecord(name: file, size: 3)))
        }
        await store.record(
            MachineCreation(request: request("cut"), failure: Explanation(problem: "The network went away.")))
        await supervisor.resume()
        let model = makeModel()
        let running = try await run(model)

        try await eventually(timeout: .seconds(3)) {
            ["win", "mac", "img"].allSatisfy { item(model, $0)?.needsInstallationFile == true }
        }
        #expect(item(model, "win")?.neededFileKind == .iso)
        #expect(item(model, "mac")?.neededFileKind == .ipsw)
        #expect(item(model, "img")?.neededFileKind == .diskImage)
        #expect(item(model, "cut")?.canResume == true && item(model, "cut")?.neededFileKind == nil)
        running.cancel()
    }

    // A file dropped on a creation waiting for its file resumes it only when it is of the kind its panel takes
    // (ADR-0122).
    // ADR-0117: an import's source is kept by its creation, which a resume hands again without a panel while it opens,
    // and forgotten once the creation is gone; a dropped machine resumes it and is kept in place of the one before.
    func waitingImport() async throws -> MachineCreation {
        var request = MachineRequest(template: .windowsImport, name: "win")
        request.installationFileName = "Windows 11"
        request.importIdentity = .keep
        let creation = MachineCreation(
            request: request, phase: .copy, installationFile: InstallationFileRecord(name: "Windows 11", size: 3),
            importSurvey: .sample())
        await store.record(creation)
        await supervisor.resume()
        return creation
    }

    func machineSource() throws -> HandedSource {
        HandedSource(try FakeHandedFiles.make(Data("VMDK".utf8), named: "Windows 11.vmdk"))
    }

    @Test func keepsAnImportsSourceByItsCreationAndResumesFromIt() async throws {
        let creation = try await waitingImport()
        let sources = FakeImportSources()
        let model = makeModel(importSources: sources)
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { item(model, "win")?.needsInstallationFile == true }
        let win = try #require(item(model, "win"))
        #expect(win.neededFileKind == .machine)
        let location = URL(filePath: "/Users/me/VMs/Windows 11")

        await model.creationStarted(
            JobStatus(id: JobID(), kind: .createMachine, summary: "", machine: "win"), importedFrom: location)
        #expect(sources.kept == [creation.id: location])

        await model.resumeImport(win)
        #expect(model.fileRequest == win.id && sources.reopened == [creation.id], "it no longer opens")
        model.fileRequestTaken()

        sources.opens(location, as: try machineSource())
        await model.resumeImport(win)
        let resumed = try await jobs.jobs()
        #expect(resumed.map(\.kind) == [.resumeCreation] && model.fileRequest == nil)
        for job in resumed {
            try? await jobs.cancelJob(job.id)
        }
        running.cancel()
    }

    @Test func aDroppedMachineResumesAnImportAndAnISOIsRefused() async throws {
        let creation = try await waitingImport()
        let sources = FakeImportSources()
        let model = makeModel(importSources: sources)
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { item(model, "win")?.needsInstallationFile == true }
        let win = try #require(item(model, "win"))
        model.selection = win.id

        let iso = try FakeHandedFiles.make(Data("ISO".utf8), named: "Win11_Arm64.iso")
        await model.resume(win, dropped: OpenedFile(name: "Win11_Arm64.iso", content: .installationFile(iso, .iso)))
        #expect(
            model.droppedFileRefusal(of: win)
                == OpenedFileProblem.wrongKind(.machine).explanation(file: "Win11_Arm64.iso"))
        #expect(try await jobs.jobs().isEmpty)

        let location = URL(filePath: "/Volumes/Backup/Windows 11")
        await model.resume(
            win, dropped: OpenedFile(name: "Windows 11", content: .machine(try machineSource(), location)))
        // The fakes import at once, and the machine that joins the library forgets its creation's source.
        let resumed = try await jobs.jobs()
        #expect(resumed.map(\.kind) == [.resumeCreation] && resumed.first?.machine == creation.id.description)
        #expect(sources.keeps.last == location)
        for job in resumed {
            try? await jobs.cancelJob(job.id)
        }
        running.cancel()
    }

    @Test func aGoneCreationForgetsItsSource() async throws {
        let creation = try await waitingImport()
        let sources = FakeImportSources()
        sources.keep(URL(filePath: "/Users/me/VMs/Windows 11"), for: creation.id)
        sources.keep(URL(filePath: "/Users/me/VMs/Old"), for: VirtualMachineID())
        let model = makeModel(importSources: sources)
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { item(model, "win") != nil }
        #expect(sources.kept.keys.sorted { $0.description < $1.description } == [creation.id])

        _ = await library.discardCreation(creation.id, removingPartial: true)
        try await model.reloadListing()
        #expect(sources.kept.isEmpty)
        running.cancel()
    }

    @Test func aDroppedFileResumesACreationOnlyWhenItIsOfItsKind() async throws {
        let request = MachineRequest(
            name: "win", image: WindowsInstallation.catalogID, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            installationFileName: "Win11_Arm64.iso")
        await store.record(
            MachineCreation(
                request: request, phase: .copy,
                installationFile: InstallationFileRecord(name: "Win11_Arm64.iso", size: 3)))
        await supervisor.resume()
        let model = makeModel()
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { item(model, "win")?.needsInstallationFile == true }
        let win = try #require(item(model, "win"))
        model.selection = win.id
        let ipsw = try FakeHandedFiles.make(Data("IPSW".utf8), named: "Mac.ipsw")

        for dropped in [
            OpenedFile(name: "Mac.ipsw", content: .installationFile(ipsw, .ipsw)),
            OpenedFile(name: "notes.txt", content: .otherKind),
        ] {
            await model.resume(win, dropped: dropped)
            #expect(
                model.droppedFileRefusal(of: win) == OpenedFileProblem.wrongKind(.iso).explanation(file: dropped.name))
        }
        await model.resume(
            win, dropped: OpenedFile(name: "locked.iso", content: .unreadable(CocoaError(.fileReadNoPermission))))
        #expect(model.failure?.action == .resume && model.failure?.machine == "win")
        #expect(model.droppedFileRefusal(of: win) == nil)
        #expect(try await jobs.jobs().isEmpty, "nothing resumes")
        model.failure = nil

        await model.resume(win, dropped: OpenedFile(name: "notes.txt", content: .otherKind))
        model.selection = nil
        #expect(model.droppedFileRefusal(of: win) == nil, "another selection forgets it")

        let iso = try FakeHandedFiles.make(Data("ISO".utf8), named: "Win11_Arm64.iso")
        await model.resume(win, dropped: OpenedFile(name: "Win11_Arm64.iso", content: .installationFile(iso, .iso)))

        let resumed = try await jobs.jobs()
        #expect(resumed.map(\.kind) == [.resumeCreation] && resumed.first?.machine == win.id.description)
        #expect(model.droppedFileRefusal(of: win) == nil)
        for job in resumed {
            try? await jobs.cancelJob(job.id)
        }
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

        try await eventually(timeout: .seconds(3)) { model.thumbnails[desk.id] != nil }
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
        try await eventually(timeout: .seconds(3)) { model.selectedInfo?.agent?.problem != nil }

        control.reportedAgentStatus = nil
        try await supervisor.record(.agentConnected(agent: "0.2.0 (c4a0547e)"), for: dev.id)

        try await eventually(timeout: .seconds(3)) { model.selectedInfo?.agent?.guest?.addresses.isEmpty == false }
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
        try await eventually(timeout: .seconds(3)) { model.selectedInfo?.agent?.guest != nil }

        var addressed = guest
        addressed.addresses = [GuestAddress(interface: "enp0s1", address: "192.168.64.3")]
        control.reportedAgentStatus = GuestAgentStatus(identity: identity, guest: addressed)
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.selectedInfo?.agent?.guest?.addresses.isEmpty == true, "not asked while inactive")

        model.isActive = true

        try await eventually(timeout: .seconds(3)) {
            model.selectedInfo?.agent?.guest?.addresses.map(\.address) == ["192.168.64.3"]
        }
        running.cancel()
    }

    // The detail's Activity follows the selected running machine on the poll while the window is active, and a
    // stopped one shows none (ADR-0076).
    @Test func followsTheSelectedMachinesActivityWhileActive() async throws {
        let dev = try await machine("dev")
        let first = MachineActivity(
            elapsed: .milliseconds(5_000), guestCPUs: 2, guestBusy: 0.03, macCPU: 0.12, watts: 0.4)
        let second = MachineActivity(
            elapsed: .milliseconds(5_000), guestCPUs: 2, guestBusy: 0.97, macCPU: 2.01, watts: 9.5)
        control.activityResult = first
        try await runMachine(dev)
        let model = makeModel()
        let running = try await run(model)
        model.isActive = true
        model.selection = dev.id
        try await eventually(timeout: .seconds(3)) { model.selectedInfo?.activity == first }

        model.isActive = false
        try await Task.sleep(for: .milliseconds(100))
        control.activityResult = second
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.selectedInfo?.activity == first, "not asked while inactive")

        model.isActive = true
        try await eventually(timeout: .seconds(3)) { model.selectedInfo?.activity == second }

        try await supervisor.report(.stopped, detail: nil, for: dev.id)
        try await eventually(timeout: .seconds(3)) { model.selectedInfo?.status.state == .stopped }
        #expect(model.selectedInfo?.activity == nil)
        running.cancel()
    }

    @Test func dropsTheGuestOfAnotherSelection() async throws {
        let dev = try await machine("dev")
        let other = try await machine("other")
        try await runMachine(dev)
        let model = makeModel()
        let running = try await run(model)
        model.selection = dev.id
        try await eventually(timeout: .seconds(3)) { model.selectedInfo?.agent != nil }

        model.selection = other.id

        #expect(model.selectedInfo == nil)
        try await eventually(timeout: .seconds(3)) { model.selectedInfo?.status.id == other.id }
        #expect(model.selectedInfo?.agent == nil)
        running.cancel()
    }

    @Test func keepsTheSelectionWhenACreationFinishes() async throws {
        let model = makeModel()
        let running = try await run(model)
        await images.holdRequests()
        _ = try await jobs.startJob(.createMachine(request("dev")))
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.isCreation == true }
        let id = try #require(item(model, "dev")?.id)
        model.selection = id

        await images.release()

        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.state == .stopped }
        #expect(model.selection == id && model.selectedItem?.isCreation == false)
        running.cancel()
    }

    @Test func cancellingACreationGivesItsNameBack() async throws {
        let model = makeModel()
        let running = try await run(model)
        await images.holdRequests()
        _ = try await jobs.startJob(.createMachine(request("dev")))
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.canCancel == true }

        await model.cancel(try #require(item(model, "dev")))

        try await eventually(timeout: .seconds(3)) { model.items.isEmpty }
        #expect(await images.cancelledDownloads == 1)
        running.cancel()
    }

    // MARK: - Paused for disk space (ADR-0046)

    static let fullVolume = "the volume holding /m/disk.img is full; the machine continues once there is room"

    // Its screen stands still, so its thumbnail is asked for once; its window and Force Stop stay offered.
    @Test func thumbnailsPausedMachines() async throws {
        let desk = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        try await runMachine(desk)
        let model = makeModel()
        let running = try await run(model)
        model.isActive = true
        try await eventually(timeout: .seconds(3)) { model.thumbnails[desk.id] != nil }
        model.isActive = false

        try await supervisor.report(
            .paused, detail: Self.fullVolume, pauseReason: .volumeFull(path: "/m/disk.img"), for: desk.id)
        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.state == .paused(Self.fullVolume) }
        let calls = service.calls("thumbnail")
        model.isActive = true
        try await eventually(timeout: .seconds(3)) { service.calls("thumbnail") == calls + 1 }
        try await Task.sleep(for: .milliseconds(150))

        #expect(service.calls("thumbnail") == calls + 1, "one since it paused")
        #expect(model.thumbnails[desk.id] != nil)
        let paused = try #require(item(model, "desk"))
        #expect(!paused.canShutDown && paused.canForceStop)
        #expect(paused.canShowWindow && paused.primaryAction == .showWindow)
        #expect(paused.shutDownStopsAtOnce)
        #expect(!paused.canStart && !paused.canDelete)
        running.cancel()
    }

    // Shut Down ends the person's pause and asks the guest (ADR-0048).
    @Test func asksTheGuestOfAMachineThePersonPaused() async throws {
        let desk = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        try await runMachine(desk)
        let model = makeModel()
        let running = try await run(model)

        try await supervisor.report(
            .paused, detail: PauseReason.person.description, pauseReason: .person, for: desk.id)

        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.pauseReason == .person }
        let paused = try #require(item(model, "desk"))
        #expect(paused.canShutDown && !paused.shutDownStopsAtOnce)
        running.cancel()
    }

    // A machine paused before its volume filled shuts down on the room it kept (ADR-0073).
    @Test func asksTheGuestOfAMachinePausedForRoom() async throws {
        let desk = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        try await runMachine(desk)
        let model = makeModel()
        let running = try await run(model)
        let low = PauseReason.volumeLow(path: "/m/disk.img", resumesAt: 6 << 30)

        try await supervisor.report(.paused, detail: low.description, pauseReason: low, for: desk.id)

        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.pauseReason == low }
        let paused = try #require(item(model, "desk"))
        #expect(paused.canShutDown && !paused.shutDownStopsAtOnce)
        running.cancel()
    }

    // A TPM that cannot save its state holds the guest as a full volume does (ADR-0051).
    @Test func forcesTheStopOfAMachineItsTPMHolds() async throws {
        let desk = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        try await runMachine(desk)
        let model = makeModel()
        let running = try await run(model)
        let unsaved = PauseReason.tpmStateUnsaved(path: "/m/tpm/tpm2-00.permall", reason: "Permission denied")

        try await supervisor.report(.paused, detail: unsaved.description, pauseReason: unsaved, for: desk.id)

        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.pauseReason == unsaved }
        let paused = try #require(item(model, "desk"))
        #expect(!paused.canShutDown && paused.canForceStop && paused.shutDownStopsAtOnce)
        running.cancel()
    }

    @Test func showsAPausedInstallation() throws {
        let request = MachineRequest(
            name: "win", image: "windows-11", cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30)
        let creation = MachineCreation(request: request)
        let status = CreationStatus(
            creation: creation, state: .inProgress(step: .installingWindows, job: nil), pauseReason: Self.fullVolume)

        let item = try #require(
            LibraryEntry.items(from: LibraryListing(machines: [], creations: [status]), templates: []).first)

        #expect(item.installationPause == Self.fullVolume)
        #expect(item.state == .creating(.installingWindows, job: nil) && item.canCancel)
    }

    // A macOS set-up runs for minutes in the installed machine, whose screen shows (ADR-0080).
    @Test func showsAMacOSSetUpAsAnInstallation() throws {
        let request = MachineRequest(
            name: "mac", image: RestoreImage.catalogID, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30)
        for step in [CreationStep.startingMacOS, .installingGuestAgent] {
            let status = CreationStatus(
                creation: MachineCreation(request: request, phase: .setUp), state: .inProgress(step: step, job: nil))

            let item = try #require(
                LibraryEntry.items(from: LibraryListing(machines: [], creations: [status]), templates: [.macOS]).first)

            #expect(item.state == .creating(step, job: nil) && item.canCancel)
            #expect(item.cancellingLosesAnInstallation && item.showsLiveScreen)
            #expect(item.progress == CreationProgress(step))
        }
    }

    // Omarchy's installer runs in its install worker, whose screen shows its own progress (ADR-0156).
    @Test func showsAnOmarchyInstallationsScreen() throws {
        let request = MachineRequest(
            name: "arch", image: "omarchy", cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            display: DisplaySpec(width: 1920, height: 1080))
        let step = CreationStep.installingLinux(installer: .omarchy)
        let status = CreationStatus(
            creation: MachineCreation(request: request, phase: .install), state: .inProgress(step: step, job: nil))

        let item = try #require(
            LibraryEntry.items(from: LibraryListing(machines: [], creations: [status]), templates: []).first)

        #expect(item.cancellingLosesAnInstallation && item.showsLiveScreen)
        #expect(item.progress == CreationProgress(step) && item.progress?.fraction == nil)
    }

    // A creation whose worker ends was cancelled already (ADR-0063).
    @Test func cannotCancelACreationThatStops() throws {
        let request = MachineRequest(
            name: "win", image: "windows-11", cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30)
        let status = CreationStatus(
            creation: MachineCreation(request: request), state: .inProgress(step: .stopping, job: nil))

        let item = try #require(
            LibraryEntry.items(from: LibraryListing(machines: [], creations: [status]), templates: []).first)

        #expect(item.state == .creating(.stopping, job: nil))
        #expect(!item.canCancel && !item.canDelete && !item.cancellingLosesAnInstallation)
    }

    // An installation's screen stands still while its machine is paused, as a paused machine's does.
    @Test func thumbnailsAPausedInstallationOnce() async throws {
        let media = try FakeHandedFiles.make(Data("ISO".utf8), named: "Win11_Arm64.iso")
        let request = MachineRequest(
            name: "win", image: WindowsInstallation.catalogID, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            installationFileName: "Win11_Arm64.iso", password: "secret")
        let creating = Task { try await supervisor.createMachine(request, media: media) }
        try await eventually(every: .milliseconds(10)) { !launcher.launched.isEmpty }
        let id = try #require(launcher.launched.last)
        _ = try await supervisor.checkIn(id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        let model = makeModel()
        let running = try await run(model)
        model.isActive = true
        try await eventually(timeout: .seconds(3)) { model.thumbnails[id] != nil }
        model.isActive = false

        try await supervisor.report(.paused, detail: Self.fullVolume, for: id)
        try await eventually(timeout: .seconds(3)) { item(model, "win")?.installationPause == Self.fullVolume }
        let calls = service.calls("thumbnail")
        model.isActive = true
        try await eventually(timeout: .seconds(3)) { service.calls("thumbnail") == calls + 1 }
        try await Task.sleep(for: .milliseconds(150))

        #expect(service.calls("thumbnail") == calls + 1, "one since it paused")
        running.cancel()
        creating.cancel()
        _ = try? await creating.value
    }

    // A notification's click: the machine selected, and the window of one that runs (ADR-0110 point 11).
    @Test func revealSelectsAMachineOrCreation() async throws {
        let stopped = try await machine("quiet", display: DisplaySpec(width: 1280, height: 800))
        let desk = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        try await runMachine(desk)
        let cut = MachineCreation(request: request("cut"))
        await store.record(cut)
        let model = makeModel()
        let running = try await run(model)
        activation.isActive = true

        #expect(item(model, "cut")?.isCreation == true && item(model, "cut")?.canResume == true)
        await model.reveal(cut.id)
        #expect(model.selection == cut.id && activation.broughtForward.isEmpty)
        await model.reveal(stopped.id)
        #expect(model.selection == stopped.id && activation.broughtForward.isEmpty)
        await model.reveal(desk.id)
        #expect(model.selection == desk.id)
        #expect(activation.broughtForward == [LibraryModel.WindowRequest(machine: desk.id, worker: 7)])
        running.cancel()
    }

    // A hidden launch may not have loaded the library: an action loads it first.
    @Test func anActionWaitsForTheLoad() async throws {
        _ = try await machine("dev")
        let model = makeModel()
        #expect(!model.isLoaded)

        #expect(await model.waitUntilLoaded(within: .seconds(5)))
        #expect(item(model, "dev") != nil)
        _ = await model.perform(.start(machine: "dev", withoutNetwork: false, queue: false))
        try await eventually(timeout: .seconds(3)) { launcher.launched.count == 1 }
    }
}

// The library shows which agent uses a machine, takes it from the agent and gives it back (ADR-0085).
extension LibraryModelTests {
    func lease(on machine: MachineConfiguration) async throws -> MachineLease {
        processes.run(500)
        let holder = LeaseHolder(
            session: .process(MachineOwner(processIdentifier: 500, startedAt: FakeProcessMonitor.defaultStart)),
            clientKey: "claude", name: "claude-code", displayName: "“claude-code” by Anthropic PBC")
        return try await supervisor.takeControl(of: machine.id, for: holder, takingSnapshot: false)
    }

    @Test func theRowNamesTheAgentAndItsPause() async throws {
        let desk = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        try await runMachine(desk)
        _ = try await lease(on: desk)
        let model = makeModel()
        let running = try await run(model)

        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.control?.name == "claude-code" }
        #expect(item(model, "desk")?.control?.isPaused == false)
        _ = try await supervisor.control(.pause, of: "desk")
        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.control?.isPaused == true }
        running.cancel()
    }

    @Test func takeControlPausesAndShowsTheWindow() async throws {
        let desk = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        try await runMachine(desk)
        _ = try await lease(on: desk)
        let model = makeModel()
        let running = try await run(model)
        activation.isActive = true
        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.canTakeControl == true }

        await model.takeControl(of: try #require(item(model, "desk")))

        #expect(service.calls("control") == 1)
        #expect(try await supervisor.info(of: "desk").control?.isPaused == true)
        #expect(control.windowShows == 1)
        #expect(activation.broughtForward.map(\.machine) == [desk.id])
        running.cancel()
    }

    @Test func commandsFollowTheLease() async throws {
        let desk = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        try await runMachine(desk)
        let model = makeModel()
        let running = try await run(model)
        let none = try #require(item(model, "desk"))
        #expect(!none.canTakeControl && !none.canResumeAgent && !none.canEndAgentSession)

        _ = try await lease(on: desk)
        try await model.reloadListing()
        let driving = try #require(item(model, "desk"))
        #expect(driving.canTakeControl && !driving.canResumeAgent && driving.canEndAgentSession)
        await model.takeControl(of: driving)
        let paused = try #require(item(model, "desk"))
        #expect(!paused.canTakeControl && paused.canResumeAgent && paused.canEndAgentSession)
        await model.resumeAgent(of: paused)
        #expect(item(model, "desk")?.canTakeControl == true)
        running.cancel()
    }

    func sessionSnapshot(of machine: MachineConfiguration, by client: String) async throws -> SnapshotRecord {
        let mark = AgentSessionMark(
            clientKey: client, clientName: client,
            session: .process(MachineOwner(processIdentifier: 4242, startedAt: .now)), startedAt: .now)
        return try await supervisor.takeSnapshot(of: machine, origin: .agentSession(mark), includingMemory: false)
    }

    // claude-code's session snapshot is taken while the question about codex's is open (ADR-0077 point 10).
    @Test(arguments: [true, false]) func undoAsksAgainWhenAnotherSessionSnapshotBecameTheLatest(confirms: Bool)
        async throws
    {
        let desk = try await machine("desk")
        let confirmed = try await sessionSnapshot(of: desk, by: "codex")
        let model = makeModel()
        let running = try await run(model)
        defer { running.cancel() }
        let entry = try #require(item(model, "desk"))
        var asked: [(snapshot: SnapshotRecord, info: MachineInfo?)] = []

        await model.undoAgentSession(of: entry, to: confirmed, info: await model.info(of: entry)) { snapshot, info in
            asked.append((snapshot, info))
            guard asked.count == 1 else { return confirms }
            _ = try? await sessionSnapshot(of: desk, by: "claude-code")
            return true
        }

        #expect(asked.map { $0.snapshot.session?.clientName } == ["codex", "claude-code"])
        #expect(asked.last?.info?.sessionSnapshot?.id == asked.last?.snapshot.id)
        #expect(model.failure == nil)
        let reverts = await store.reverts.map(\.snapshot)
        #expect(reverts == (confirms ? asked.suffix(1).map(\.snapshot.id) : []))
    }
}

// A suspended machine's row says so and offers Resume, as Start; it can be deleted, not shut down (ADR-0064).
@Suite struct LibrarySuspendedEntryTests {
    @Test func showsASuspendedMachineThatStartsByResuming() throws {
        let configuration = MachineConfiguration(
            name: "dev", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "me"))
        let suspension = Suspension(savedAt: .now, hostBuild: nil, bytes: 1 << 30, flushed: true, networkPath: .direct)
        let status = VirtualMachineStatus(
            id: configuration.id, name: "dev", state: .suspended, suspension: suspension)

        let item = try #require(
            LibraryEntry.items(
                from: LibraryListing(machines: [ListedMachine(status: status, configuration: configuration)]),
                templates: []
            ).first)

        #expect(item.state == .suspended(suspension, nil) && item.isSuspended)
        #expect(item.canStart && item.primaryAction == .start && item.canDelete)
        #expect(!item.canShutDown && !item.canForceStop)
    }

    // Its agent's lease stays, but nothing runs to take from the agent or give back until it resumes.
    @Test func offersOnlyTheEndOfItsAgentsSession() throws {
        let configuration = MachineConfiguration(
            name: "dev", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "me"))
        let suspension = Suspension(savedAt: .now, hostBuild: nil, bytes: 1 << 30, flushed: true, networkPath: .direct)
        for isPaused in [false, true] {
            var status = VirtualMachineStatus(
                id: configuration.id, name: "dev", state: .suspended, suspension: suspension)
            status.control = ControlSummary(
                holder: "“claude-code” by Anthropic PBC", name: "claude-code", isPaused: isPaused)

            let item = try #require(
                LibraryEntry.items(
                    from: LibraryListing(machines: [ListedMachine(status: status, configuration: configuration)]),
                    templates: []
                ).first)

            #expect(!item.canTakeControl && !item.canResumeAgent && item.canEndAgentSession, "paused \(isPaused)")
        }
    }
}
