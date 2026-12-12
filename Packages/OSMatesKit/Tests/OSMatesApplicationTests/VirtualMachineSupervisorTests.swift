import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorTests {
    let networks = FakeNetworkProvider()
    let launcher = FakeWorkerLauncher()
    let control = FakeMachineControl()
    let store = FakeMachineStore()
    let images = FakeImageProvider()
    let secrets = FakeSecretStore()
    let processes = FakeProcessMonitor(running: [4242])
    let bundleLock = FakeBundleLock()
    let exporter = FakeDiskExporter()
    let library: MachineLibrary

    init() {
        library = .fake(store: store, images: images, secrets: secrets, bundleLock: bundleLock, exporter: exporter)
    }

    // `launcher` stands for a daemon of its own, as one that died before the test's restart (ADR-0063).
    func makeSupervisor(
        setupBootTimeout: Duration = .seconds(10), rejoinGrace: Duration = .milliseconds(50),
        thumbnailReuse: Duration = .seconds(2), finalThumbnail: Duration = .seconds(2),
        installTimeout: Duration = .seconds(2 * 60 * 60), setUpTimeout: Duration = .seconds(30 * 60),
        desktopSetUpTimeout: Duration = .seconds(60 * 60), desktopStopGrace: Duration = .seconds(2 * 60),
        installerSetUpTimeout: Duration = .seconds(20 * 60), workerExit: Duration = .seconds(10),
        powerOffTimeout: Duration = .milliseconds(100), forceQuitTimeout: Duration = .milliseconds(100),
        stopTimeout: Duration = .seconds(65), turnOffWait: Duration = .seconds(10),
        recordRetention: Duration = .seconds(3600),
        sshAddressWait: Duration = .milliseconds(300), launcher: FakeWorkerLauncher? = nil,
        suspensions: FakeSuspensionStore? = nil, agentHintDelay: Duration = .seconds(180),
        signInVerification: Duration = .seconds(1), signInFocus: Duration = .milliseconds(500),
        firstLogonRead: Duration = .milliseconds(50), clock: any Clock<Duration> = SuspendingClock(),
        xcodeBootWait: Duration = .seconds(10), library: MachineLibrary? = nil, editions: Editions = .everything,
        networkRecords: FakeNetworkRecordStore? = nil, hostNetwork: FakeHostNetwork = FakeHostNetwork()
    ) -> VirtualMachineSupervisor {
        let timing = VirtualMachineSupervisor.Timing(
            setupBootTimeout: setupBootTimeout, signInSettle: .milliseconds(100), signInQuiet: .milliseconds(1),
            signInVerification: signInVerification,
            rejoinGrace: rejoinGrace, thumbnailReuse: thumbnailReuse, finalThumbnail: finalThumbnail,
            installTimeout: installTimeout, setUpTimeout: setUpTimeout,
            desktopSetUpTimeout: desktopSetUpTimeout, desktopStopGrace: desktopStopGrace,
            installerSetUpTimeout: installerSetUpTimeout,
            xcodeBootWait: xcodeBootWait, xcodePoll: .milliseconds(10), xcodeStopWait: .seconds(10),
            workerExit: workerExit,
            powerOffTimeout: powerOffTimeout,
            forceQuitTimeout: forceQuitTimeout, stopTimeout: stopTimeout, turnOffWait: turnOffWait,
            sshAddressWait: sshAddressWait,
            sshAccess: SSHAccess.Timing(hostKeyWait: .milliseconds(100), poll: .milliseconds(10)),
            recordRetention: recordRetention, signInFocus: signInFocus,
            signInFocusRound: .milliseconds(20), agentHintDelay: agentHintDelay, firstLogonRead: firstLogonRead,
            clock: clock)
        return VirtualMachineSupervisor(
            networks: networks, launcher: launcher ?? self.launcher, library: library ?? self.library,
            hostNetwork: hostNetwork, processes: processes,
            processIdentifier: 100, version: "1.0", timing: timing, suspensions: suspensions, editions: editions,
            networkRecords: networkRecords)
    }

    // The library's, the image cache's, the folder of OSMates' ssh_config (ADR-0056) and of spec files' machines' disc
    // clones (ADR-0152).
    static func protectedFolders(_ store: FakeMachineStore) -> [URL] {
        [
            store.library, FakeImageProvider().directory, store.sshConfiguration.deletingLastPathComponent(),
            specFileDiscClones,
        ]
    }

    static let specFileDiscClones = URL(filePath: "/fake/Discs", directoryHint: .isDirectory)

    static func ownDiscs(_ id: VirtualMachineID, _ store: FakeMachineStore) -> [URL] {
        let staging = store.stagingBundle(for: id)
        return [staging.answerFile, staging.installationMedia, staging.agentDisc, store.bundle(for: id).agentDisc]
    }

    @Test func startLaunchesAWorkerAndReportsStarting() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()

        let status = try await supervisor.start(spec)

        #expect(status.state == .starting)
        #expect(launcher.launched == [spec.id])
    }

    // Notices and the watchdog hear of every event in the supervisor's order, without a poll (ADR-0110 point 2).
    @Test func pushesEveryEventToItsNoticeSink() async throws {
        let supervisor = makeSupervisor()
        let sink = FakeMachineEventSink()
        let watchdog = FakeMachineEventSink()
        await supervisor.notify(with: sink)
        await supervisor.notify(with: watchdog)
        let machine = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        _ = try await supervisor.startMachine(named: "dev")
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        try await supervisor.record(.guestUnresponsive, for: machine.id)

        let kinds = sink.events.map(\.kind)
        #expect(kinds.first == .creationStarted && kinds.contains(.created))
        #expect(kinds.contains(.state(.running, detail: nil)) && kinds.last == .guestUnresponsive)
        #expect(sink.events == (try await supervisor.events(after: nil, of: nil, waiting: .zero)))
        #expect(sink.events.map(\.sequence) == sink.events.map(\.sequence).sorted())
        #expect(watchdog.events == sink.events)
    }

    @Test func rejectsAnInvalidSpecWithoutLaunching() async {
        let supervisor = makeSupervisor()
        var spec = Fixtures.spec()
        spec.cpuCount = 0

        await #expect(throws: ServiceError.self) { try await supervisor.start(spec) }
        #expect(launcher.launched.isEmpty)
    }

    @Test func rejectsStartingAMachineThatIsAlreadyRunning() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)

        await #expect(throws: ServiceError.alreadyRunning(spec.name)) { try await supervisor.start(spec) }
    }

    @Test func marksTheMachineFailedWhenTheWorkerCannotLaunch() async throws {
        let supervisor = makeSupervisor()
        launcher.fail(with: TestFailure())
        let spec = Fixtures.spec()

        await #expect(throws: ServiceError.self) { try await supervisor.start(spec) }
        #expect(try await supervisor.virtualMachines().first?.state == .failed)
    }

    @Test func checkInRecordsTheWorkerAndReturnsTheSpec() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)

        let assignment = try await supervisor.checkIn(spec.id, worker: 4242, control: control)

        #expect(assignment.spec == spec)
        #expect(assignment.sharedNetwork == nil)
        #expect(networks.acquired.isEmpty)
        #expect(try await supervisor.virtualMachines().first?.workerProcessIdentifier == 4242)
    }

    @Test func checkInLeasesTheSharedNetworkForADaemonOwnedNetwork() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.sharedNetworkSpec()
        _ = try await supervisor.start(spec)

        let assignment = try await supervisor.checkIn(spec.id, worker: 4242, control: control)

        #expect(assignment.sharedNetwork?.networkName == "lab")
        #expect(networks.acquired.map(\.name) == ["lab"])
        #expect(try await supervisor.status().runningNetworks.map(\.name) == ["lab"])
    }

    // Before the worker ends, so that its exit does not take the reason's place (ADR-0078).
    @Test func aCheckInWhoseNetworkCannotBeLeasedFailsTheMachine() async throws {
        let supervisor = makeSupervisor()
        networks.fail(with: TestFailure())
        let spec = Fixtures.sharedNetworkSpec()
        _ = try await supervisor.start(spec)

        await #expect(throws: ServiceError.invalidSpecification("simulated failure")) {
            try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        }
        launcher.exit(4242)
        let status = try #require(try await supervisor.virtualMachines().first { $0.id == spec.id })
        #expect(status.state == .failed)
        #expect(status.detail == String(describing: ServiceError.invalidSpecification("simulated failure")))
    }

    @Test func rejectsCheckInForAnUnknownMachine() async {
        let supervisor = makeSupervisor()
        let id = VirtualMachineID()

        await #expect(throws: ServiceError.unknownMachine(id)) {
            try await supervisor.checkIn(id, worker: 1, control: control)
        }
    }

    @Test func recordsReportedStates() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)

        try await supervisor.report(.running, detail: nil, for: spec.id)

        #expect(try await supervisor.virtualMachines().first?.state == .running)
    }

    @Test func marksAMachineFailedWhenItsWorkerExits() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)

        launcher.exit(4242)

        let status = try #require(try await supervisor.virtualMachines().first)
        #expect(status.state == .failed)
        #expect(status.detail != nil)
    }

    // A worker asked to quit suspends its machine, so a stop goes through its session (ADR-0064).
    @Test func stopsThroughTheWorkerNotByQuitting() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)

        try await supervisor.stop(spec.id)

        #expect(control.stopCount == 1 && launcher.terminated.isEmpty)
        #expect(try await supervisor.virtualMachines().first?.state == .stopping)
    }

    @Test func cannotStopAMachineWhoseWorkerHasNotCheckedIn() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)

        await #expect(throws: ServiceError.workerNotReady(spec.name)) { try await supervisor.stop(spec.id) }
    }

    @Test func allowsRestartingAMachineThatHasStopped() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(.stopped, detail: nil, for: spec.id)

        let status = try await supervisor.start(spec)

        #expect(status.state == .starting)
        #expect(launcher.launched == [spec.id, spec.id])
    }

    @Test func aRestartedSupervisorAdoptsARejoiningMachine() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()

        let assignment = try await supervisor.rejoin(
            MachineAssignment(spec: spec), state: .running, worker: 4242, control: control)

        #expect(
            assignment
                == MachineAssignment(
                    spec: spec, protectedFolders: Self.protectedFolders(store), ownDiscs: Self.ownDiscs(spec.id, store),
                    discClones: Self.specFileDiscClones.appending(
                        path: spec.id.description, directoryHint: .isDirectory))
        )
        let status = try #require(try await supervisor.virtualMachines().first)
        #expect(status.id == spec.id)
        #expect(status.state == .running)
        #expect(status.workerProcessIdentifier == 4242)
        #expect(launcher.launched.isEmpty)
    }

    @Test func anAdoptedMachineCanBeStopped() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.rejoin(MachineAssignment(spec: spec), state: .running, worker: 4242, control: control)

        try await supervisor.stop(spec.id)

        #expect(control.stopCount == 1)
    }

    @Test func aRestartedSupervisorLeasesANewSharedNetwork() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.sharedNetworkSpec()
        let previous = NetworkLease(networkName: "lab")

        let assignment = try await supervisor.rejoin(
            MachineAssignment(spec: spec, sharedNetwork: previous), state: .running, worker: 4242, control: control)

        let lease = try #require(assignment.sharedNetwork)
        #expect(lease != previous)
        #expect(lease.networkName == "lab")
        #expect(networks.acquired.map(\.name) == ["lab"])
    }

    @Test func aSupervisorThatKnowsTheMachineKeepsItsNetwork() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.sharedNetworkSpec()
        _ = try await supervisor.start(spec)
        let assignment = try await supervisor.checkIn(spec.id, worker: 4242, control: control)

        let renewed = try await supervisor.rejoin(assignment, state: .running, worker: 4242, control: control)

        #expect(renewed == assignment)
        #expect(networks.acquired.count == 1)
        #expect(try await supervisor.virtualMachines().first?.state == .running)
    }

    @Test func rejectsAnInvalidSpecOnRejoin() async throws {
        let supervisor = makeSupervisor()
        var spec = Fixtures.spec()
        spec.cpuCount = 0

        await #expect(throws: ServiceError.self) {
            try await supervisor.rejoin(MachineAssignment(spec: spec), state: .running, worker: 4242, control: control)
        }
        #expect(try await supervisor.virtualMachines().isEmpty)
    }

    func runningMachineWithDisplay(_ supervisor: VirtualMachineSupervisor) async throws -> VirtualMachineSpec {
        var spec = Fixtures.spec()
        spec.display = DisplaySpec(width: 1024, height: 768)
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)
        return spec
    }

    @Test func screenshotAsksTheMachinesWorker() async throws {
        let supervisor = makeSupervisor()
        let spec = try await runningMachineWithDisplay(supervisor)

        let screenshot = try await supervisor.screenshot(of: spec.id)

        #expect(screenshot.width == 1024 && screenshot.height == 768)
        #expect(control.screenshots == 1)
    }

    @Test func performValidatesAndForwardsTheActions() async throws {
        let supervisor = makeSupervisor()
        let spec = try await runningMachineWithDisplay(supervisor)
        let actions: [InputAction] = [
            .type("Hi"), .click(at: DisplayPoint(x: 10, y: 20), button: .left, count: 2, modifiers: [.shift]),
        ]

        try await supervisor.perform(actions, on: spec.id)

        #expect(control.performed == actions)
        #expect(control.performers == [.osmatesd], "an in-process caller is osmatesd")
    }

    func runningMachine(
        _ supervisor: VirtualMachineSupervisor, control: FakeMachineControl, worker: Int32
    ) async throws -> VirtualMachineSpec {
        var spec = Fixtures.spec(name: "m\(worker)")
        spec.display = DisplaySpec(width: 1024, height: 768)
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: worker, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)
        return spec
    }

    // ADR-0074: a client's session names its caller, and its end goes only to the workers it left a key or button down
    // on, once.
    @Test func tellsOnlyTheWorkersACallerLeftInputDownOn() async throws {
        let supervisor = makeSupervisor()
        let (first, second) = (FakeMachineControl(), FakeMachineControl())
        let one = try await runningMachine(supervisor, control: first, worker: 4242)
        let two = try await runningMachine(supervisor, control: second, worker: 4243)
        let agent = InputCaller.client(UUID())

        try await supervisor.perform([.press(Keystroke(.a))], on: one.id, by: agent, frame: nil)
        try await supervisor.perform([.keyDown(.shift)], on: two.id, by: agent, frame: nil)
        await supervisor.sessionEnded(agent)

        #expect(first.performers == [agent] && second.performers == [agent])
        #expect(first.endedCallers.isEmpty)
        #expect(second.endedCallers == [agent])
        await supervisor.sessionEnded(agent)
        #expect(second.endedCallers == [agent], "told once")
    }

    // An agent's session's caller is its process, whose end lets go what its commands left down (ADR-0143).
    @Test func anAgentsSessionEndLetsGoWhatItHeld() async throws {
        let supervisor = makeSupervisor()
        let spec = try await runningMachineWithDisplay(supervisor)
        let agent = InputCaller.agent(
            .process(MachineOwner(processIdentifier: 300, startedAt: Date(timeIntervalSince1970: 300))))

        try await supervisor.perform([.keyDown(.shift)], on: spec.id, by: agent, origin: .agent, frame: nil)
        await supervisor.sessionEnded(agent)

        #expect(control.endedCallers == [agent])
    }

    @Test func aSessionThatHeldNothingTellsNoWorker() async throws {
        let supervisor = makeSupervisor()
        let spec = try await runningMachineWithDisplay(supervisor)
        let agent = InputCaller.client(UUID())
        try await supervisor.perform(
            [.keyDown(.a), .keyUp(.a)], on: spec.id, by: InputCaller.client(UUID()), frame: nil)

        try await supervisor.perform(
            [.type("ab"), .move(to: DisplayPoint(x: 1, y: 2))], on: spec.id, by: agent, frame: nil)
        await supervisor.sessionEnded(agent)
        await supervisor.sessionEnded(InputCaller.client(UUID()))

        #expect(control.endedCallers.isEmpty)
    }

    // A refused request leaves nothing down to hear of.
    @Test func aRefusedRequestLeavesNoWorkerToTell() async throws {
        let supervisor = makeSupervisor()
        let spec = try await runningMachineWithDisplay(supervisor)
        let agent = InputCaller.client(UUID())
        await #expect(throws: ServiceError.self) {
            try await supervisor.perform(
                [.keyDown(.a), .click(at: DisplayPoint(x: 1, y: 1), button: .left, count: 4, modifiers: [])],
                on: spec.id, by: agent, frame: nil)
        }

        await supervisor.sessionEnded(agent)

        #expect(control.performed.isEmpty && control.endedCallers.isEmpty)
    }

    // The library offers Show Window for a paused machine too (ADR-0074).
    @Test func showWindowGoesToTheWorker() async throws {
        let supervisor = makeSupervisor()
        let spec = try await runningMachineWithDisplay(supervisor)

        try await supervisor.showWindow(of: spec.id)
        #expect(control.windowShows == 1)
        try await supervisor.report(.paused, detail: PauseReason.person.description, for: spec.id)
        try await supervisor.showWindow(of: spec.id)

        #expect(control.windowShows == 2)
    }

    // And for a stopping one, whether or not its stop waits for Windows.
    @Test func showWindowGoesToAStoppingWorker() async throws {
        let supervisor = makeSupervisor()
        let spec = try await runningMachineWithDisplay(supervisor)

        try await supervisor.stop(spec.id)
        try await supervisor.showWindow(of: spec.id)
        #expect(control.windowShows == 1)
        try await supervisor.report(
            .stopping, detail: "Windows is installing updates",
            shutdownWait: ShutdownWait(work: .installingUpdates, since: .now), for: spec.id)
        try await supervisor.showWindow(of: spec.id)

        #expect(control.windowShows == 2)
    }

    // ADR-0066: a request types for at most 30 seconds, refused before anything is typed.
    @Test func refusesARequestThatTypesTooLong() async throws {
        let supervisor = makeSupervisor()
        let spec = try await runningMachineWithDisplay(supervisor)
        let half = String(repeating: "Aa", count: 300)

        await #expect(throws: ServiceError.invalidInput(InputError.typingTooLong(.seconds(36)).description)) {
            try await supervisor.perform([.type(half), .type(half)], on: spec.id)
        }

        #expect(control.performed.isEmpty)
        try await supervisor.perform([.type(half)], on: spec.id)
        #expect(control.performed == [.type(half)])
    }

    // The worker checks points against what the display shows when the actions run (ADR-0044).
    @Test func checksOnlyTheShapeOfInput() async throws {
        let supervisor = makeSupervisor()
        let resized = FakeMachineControl(display: DisplaySpec(width: 1600, height: 1000))
        var spec = Fixtures.spec()
        spec.display = DisplaySpec(width: 1024, height: 768)
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: resized)
        try await supervisor.report(.running, detail: nil, for: spec.id)

        try await supervisor.perform([.move(to: DisplayPoint(x: 1500, y: 900))], on: spec.id)
        await #expect(throws: ServiceError.self) {
            try await supervisor.perform(
                [.click(at: DisplayPoint(x: 1, y: 1), button: .left, count: 4, modifiers: [])], on: spec.id)
        }
        #expect(resized.performed == [.move(to: DisplayPoint(x: 1500, y: 900))])
    }

    @Test func aMachineWithoutADisplayCannotBeCaptured() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)

        await #expect(throws: ServiceError.displayUnavailable(spec.name)) {
            try await supervisor.screenshot(of: spec.id)
        }
    }

    // The request waits out the start's 30 seconds on a clock only the test moves.
    @Test func aStartingMachineCannotBeControlledYet() async throws {
        let clock = ManualClock()
        let supervisor = makeSupervisor(clock: clock)
        var spec = Fixtures.spec()
        spec.display = DisplaySpec(width: 1024, height: 768)
        _ = try await supervisor.start(spec)

        let screenshot = Task { [spec] in try await supervisor.screenshot(of: spec.id) }
        defer { screenshot.cancel() }
        try await Self.looksAgain(at: clock)
        clock.advance(by: VirtualMachineSupervisor.startTimeout - .milliseconds(1))
        try await Self.looksAgain(at: clock)
        clock.advance(by: .milliseconds(1))

        await #expect(throws: ServiceError.workerNotReady(spec.name)) { try await Self.value(of: screenshot) }
    }

    // A task's value, which the test's time limit ends by cancelling the task, as awaiting it alone would not.
    static func value<Value: Sendable>(of task: Task<Value, any Error>) async throws -> Value {
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    // A wait looked at the clock twice more, so it has seen where the clock last moved to.
    static func looksAgain(at clock: ManualClock) async throws {
        let before = clock.looks
        try await eventually(timeout: .seconds(30), every: .milliseconds(5)) { clock.looks >= before + 2 }
        try #require(clock.looks >= before + 2)
    }

    // MARK: - Guest agent

    func runningMachine(_ supervisor: VirtualMachineSupervisor) async throws -> VirtualMachineSpec {
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)
        return spec
    }

    @Test func forwardsGuestRequestsToTheWorker() async throws {
        let supervisor = makeSupervisor()
        let spec = try await runningMachine(supervisor)

        _ = try await supervisor.run(GuestCommand(["id", "-u"], user: "me"), in: spec.id, machine: spec.name)
        try await supervisor.writeFile(
            GuestFileWrite(path: "/home/me/a", offset: 0, data: Data("abc".utf8), truncates: true), in: spec.id)
        let chunk = try await supervisor.readFile("/home/me/a", offset: 1, length: 1, in: spec.id)

        #expect(control.guest.commands == [GuestCommand(["id", "-u"], user: "me")])
        var info = try await supervisor.guestInfo(of: spec.id)
        #expect(info.time != nil)
        info.time = nil
        #expect(info == FakeGuestAgent.info)
        #expect(chunk == GuestFileChunk(data: Data("b".utf8), isEnd: false))
    }

    @Test func rejectsInvalidGuestRequestsWithoutForwardingThem() async throws {
        let supervisor = makeSupervisor()
        let spec = try await runningMachine(supervisor)

        await #expect(throws: ServiceError.invalidGuestRequest(GuestRequestError.noProgram.description)) {
            try await supervisor.run(GuestCommand([]), in: spec.id, machine: spec.name)
        }
        await #expect(throws: ServiceError.invalidGuestRequest(GuestRequestError.emptyUser.description)) {
            try await supervisor.startFollowing(GuestProcessRequest(["id"], user: ""), in: spec.id, machine: spec.name)
        }
        await #expect(throws: ServiceError.invalidGuestRequest(GuestRequestError.relativePath("a").description)) {
            try await supervisor.readFile("a", offset: 0, length: 1, in: spec.id)
        }
        await #expect(throws: ServiceError.invalidGuestRequest(GuestRequestError.invalidReadLength(0).description)) {
            try await supervisor.readFile("/a", offset: 0, length: 0, in: spec.id)
        }
        let oversized = GuestFileWrite(
            path: "/a", offset: 0, data: Data(count: GuestFile.maximumChunk + 1), truncates: true)
        await #expect(throws: ServiceError.self) { try await supervisor.writeFile(oversized, in: spec.id) }
        let past = GuestRequestError.invalidStage(offset: .max, total: 8)
        await #expect(throws: ServiceError.invalidGuestRequest(past.description)) {
            try await supervisor.stageClipboard(stage: 1, offset: .max, total: 8, data: Data(count: 1), in: spec.id)
        }
        #expect(control.guest.commands.isEmpty)
        #expect(control.guest[file: "/a"] == nil)
    }

    @Test func guestRequestsWaitForAStartingMachine() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)

        let request = Task { try await supervisor.run(GuestCommand(["true"]), in: spec.id, machine: spec.name) }
        try await Task.sleep(for: .milliseconds(200))
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)

        #expect(try await request.value.exitCode == 0)
    }

    @Test func aStoppedMachineHasNoGuestAgent() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()

        await #expect(throws: ServiceError.unknownMachine(spec.id)) {
            try await supervisor.run(GuestCommand(["true"]), in: spec.id, machine: spec.name)
        }
    }

    // MARK: - Library machines

    func createMachine(_ name: String = "dev", in supervisor: VirtualMachineSupervisor) async throws
        -> MachineConfiguration
    {
        try await supervisor.createMachine(
            MachineRequest(name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
    }

    @Test func listsLibraryMachinesThatAreNotRunningAsStopped() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)

        let statuses = try await supervisor.virtualMachines()
        #expect(statuses.map(\.name) == ["dev"])
        #expect(statuses.first?.id == machine.id && statuses.first?.state == .stopped)
    }

    @Test func startsALibraryMachineByNameFromItsBundle() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)

        let status = try await supervisor.startMachine(named: "dev")
        #expect(status.id == machine.id && status.state == .starting)
        #expect(launcher.launched == [machine.id])
        // The seed is written again before the boot, so that it carries the current guest agent.
        #expect(await store.rewrittenSeeds[machine.id]?.count == 1)
        let assignment = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        let bundle = store.bundle(for: machine.id)
        #expect(assignment.spec.boot == .uefi(UEFIBoot(variableStore: bundle.variableStore)))
        #expect(assignment.spec.disks.first?.image == bundle.rootDisk)
    }

    @Test func refusesToDeleteARunningMachine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await supervisor.startMachine(named: machine.id.description)

        await #expect(throws: ServiceError.machineRunning("dev")) { try await supervisor.deleteMachine(named: "dev") }

        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        try await supervisor.deleteMachine(named: "dev")
        #expect(try await supervisor.virtualMachines().isEmpty)
    }

    @Test func reportsAnUnknownMachineName() async throws {
        await #expect(throws: ServiceError.noSuchMachine("ghost")) {
            try await makeSupervisor().startMachine(named: "ghost")
        }
    }
}

extension VirtualMachineSupervisorTests {
    func runMachine(_ machine: MachineConfiguration, in supervisor: VirtualMachineSupervisor, worker: Int32 = 7)
        async throws -> MachineAssignment
    {
        _ = try await supervisor.startMachine(named: machine.name)
        let assignment = try await supervisor.checkIn(machine.id, worker: worker, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        return assignment
    }

    @Test func snapshotsAStoppedMachineFromItsFiles() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)

        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)

        #expect(snapshot.name == "clean" && !snapshot.includesMemory)
        #expect(try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).map(\.record) == [snapshot])
        #expect(await store.stagedSnapshots[machine.id]?.isEmpty ?? true)
        #expect(control.snapshots.isEmpty)
    }

    @Test func savesMemoryOnlyWhileTheMachineRuns() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        await #expect(throws: ServiceError.self) {
            try await supervisor.createSnapshot(of: "dev", named: nil, includingMemory: true)
        }
        #expect(try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).isEmpty)
    }

    @Test func asksTheWorkerToSnapshotARunningMachine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)

        let snapshot = try await supervisor.createSnapshot(of: "dev", named: nil, includingMemory: true)

        #expect(snapshot.includesMemory)
        #expect(control.snapshots == [store.bundle(for: machine.id).stagedSnapshot(snapshot.id).url])
        #expect(try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).map(\.id) == [snapshot.id])
    }

    @Test func marksADiskSnapshotWhoseGuestDidNotFlushItsDisks() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)

        let flushed = try await supervisor.createSnapshot(of: "dev", named: "flushed", includingMemory: false)
        control.guest.disconnect()
        let unflushed = try await supervisor.createSnapshot(of: "dev", named: "unflushed", includingMemory: false)

        #expect(!flushed.isCrashConsistent && flushed.caveat == nil)
        #expect(unflushed.isCrashConsistent && unflushed.contents == "disk, as after a power cut")
        #expect(
            try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).map(\.record.isCrashConsistent)
                == [false, true])
    }

    @Test func revertingToMemoryTurnsTheMachineOffAndResumesItFromTheSnapshot() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await runMachine(machine, in: supervisor)
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "warm", includingMemory: true)

        let revert = Task { try await supervisor.revert("dev", to: "warm") }
        // The worker exits once it has turned the machine off.
        while control.powerOffCount == 0 { await Task.yield() }
        launcher.exit(7)
        let status = try await revert.value.status

        #expect(control.powerOffCount == 1 && control.stopCount == 0)
        #expect(await store.reverts.map(\.snapshot) == [snapshot.id])
        #expect(status.state == .starting && launcher.launched == [machine.id, machine.id])
        let assignment = try await supervisor.checkIn(machine.id, worker: 8, control: control)
        #expect(
            assignment.spec.savedState == .snapshot(store.bundle(for: machine.id).snapshot(snapshot.id).savedState.url))
    }

    @Test func revertingAStoppedMachineToItsDiskLeavesItStopped() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)

        let status = try await supervisor.revert("dev", to: snapshot.id.uuidString).status

        #expect(status.state == .stopped)
        #expect(launcher.launched.isEmpty)
        #expect(await store.reverts.map(\.machine) == [machine.id])
    }

    @Test func deletesSnapshotsByName() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        try await supervisor.deleteSnapshot("clean", of: "dev")
        #expect(try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).isEmpty)
        await #expect(throws: ServiceError.noSuchSnapshot("clean")) {
            try await supervisor.deleteSnapshot("clean", of: "dev")
        }
    }
}

extension VirtualMachineSupervisorTests {
    @Test func movesWholeFilesInChunks() async throws {
        let supervisor = makeSupervisor()
        let spec = try await runningMachine(supervisor)
        let contents = Data((0..<(GuestFile.maximumChunk * 2 + 10)).map { UInt8($0 % 251) })

        var pieces = [contents.prefix(100), contents.dropFirst(100)].makeIterator()
        try await supervisor.writeFile("/data", mode: 0o600, in: spec.id) { pieces.next().map { Data($0) } }
        var read = Data()
        let complete = try await supervisor.readFile("/data", in: spec.id) { read.append($0) }
        var head = Data()
        let partial = try await supervisor.readFile("/data", in: spec.id, limit: 10) { head.append($0) }

        #expect(control.guest[file: "/data"] == contents)
        #expect(read == contents && complete)
        #expect(head == contents.prefix(10) && !partial)
    }

    @Test func writesAnEmptyFile() async throws {
        let supervisor = makeSupervisor()
        let spec = try await runningMachine(supervisor)
        control.guest[file: "/empty"] = Data("old".utf8)

        try await supervisor.writeFile("/empty", in: spec.id) { nil }

        #expect(control.guest[file: "/empty"] == Data())
    }
}

extension VirtualMachineSupervisorTests {
    func launchedWorker(by launcher: FakeWorkerLauncher? = nil) async throws -> VirtualMachineID {
        let launcher = launcher ?? self.launcher
        try await eventually(timeout: .seconds(30), every: .milliseconds(10)) { !launcher.launched.isEmpty }
        return try #require(launcher.launched.last)
    }

    static let macOSRequest = MachineRequest(
        name: "mac", image: RestoreImage.catalogID, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
        password: "secret")

    func installMacOS(in supervisor: VirtualMachineSupervisor) async throws -> MachineConfiguration {
        let creation = Task { try await supervisor.createMachine(Self.macOSRequest) }
        let id = try await launchedWorker()
        let assignment = try await supervisor.checkIn(id, worker: 9, control: control)
        guard case .macOS(let boot) = assignment.spec.boot else { throw TestFailure() }
        #expect(boot.restoreImage != nil)
        #expect(assignment.spec.provisioning == nil, "the installer boots no account")
        try await supervisor.reportProgress(0.5, for: id)
        try await eventually {
            try await supervisor.creations().map(\.state) == [
                .inProgress(step: .installingMacOS(fraction: 0.5), job: nil)
            ]
        }
        try await finishInstalling(id, in: supervisor)
        _ = try await setUpMacOS(id, in: supervisor)
        return try await creation.value
    }

    // The installer's worker reports macOS installed and quits; the set-up's worker comes next (ADR-0080).
    func finishInstalling(
        _ id: VirtualMachineID, in supervisor: VirtualMachineSupervisor, launcher: FakeWorkerLauncher? = nil
    ) async throws {
        let launcher = launcher ?? self.launcher
        launcher.nextWorker = 10
        try await supervisor.report(.stopped, detail: "macOS is installed.", for: id)
        launcher.exit(9)
    }

    // The set-up's worker, which reports its steps before the guest's own stop, and quits.
    func setUpMacOS(
        _ id: VirtualMachineID, in supervisor: VirtualMachineSupervisor, launches: Int = 2,
        stoppingAt last: CreationStep = .finishing
    ) async throws -> MachineAssignment {
        try await eventually(every: .milliseconds(5)) { launcher.launched.count == launches }
        let assignment = try await supervisor.checkIn(id, worker: 10, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        try await supervisor.reportStep(.installingGuestAgent, for: id)
        if last == .finishing {
            try await supervisor.reportStep(.finishing, for: id)
        }
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(10)
        return assignment
    }

    @Test func installsAMacOSMachineBeforeItJoinsTheLibrary() async throws {
        let supervisor = makeSupervisor()

        let machine = try await installMacOS(in: supervisor)

        #expect(await store.configurations[machine.id] == machine)
        #expect(await store.staged.isEmpty)
        #expect(try await supervisor.virtualMachines().map(\.state) == [.stopped])
    }

    @Test func keepsAMacOSCreationThatFailsToInstallForResume() async throws {
        let supervisor = makeSupervisor()
        let creation = Task { try await supervisor.createMachine(Self.macOSRequest) }
        let id = try await launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: control)
        try await supervisor.report(.failed, detail: "The installer failed.", for: id)
        launcher.exit(9)

        await #expect(throws: ServiceError.installationFailed("The installer failed.")) { try await creation.value }
        #expect(await store.records[id] != nil, "the record stays for Resume and Delete")
        #expect(secrets.keys == [id.description])
        #expect(try await supervisor.virtualMachines().isEmpty)
        #expect(
            try await supervisor.creations().map(\.state) == [
                .interrupted(.failed(ServiceError.installationFailed("The installer failed.").explanation))
            ])
    }

    static let windowsRequest = MachineRequest(
        name: "win", image: WindowsInstallation.catalogID, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
        installationFileName: "Win11_Arm64.iso", password: "secret")

    static func windowsMedia() throws -> HandedFile {
        try FakeHandedFiles.make(Data("ISO".utf8), named: "Win11_Arm64.iso")
    }

    func createWindows(in supervisor: VirtualMachineSupervisor) throws -> Task<MachineConfiguration, any Error> {
        let media = try Self.windowsMedia()
        return Task { try await supervisor.createMachine(Self.windowsRequest, media: media) }
    }

    static let setupPath = "from PciRoot(0x0)/Pci(0x1,0x0)/USB(0x3,0x0)"
    static let startsSetup = "BdsDxe: starting Boot0080 \"Windows Setup\" \(setupPath)\r\n"

    // The firmware boots Setup from the answer disc in the first drive, and nothing is sent to the machine (ADR-0051).
    @Test func installsWindowsWithoutAKeyBeforeTheMachineJoinsTheLibrary() async throws {
        let supervisor = makeSupervisor()
        let creation = try createWindows(in: supervisor)
        let id = try await launchedWorker()
        let assignment = try await supervisor.checkIn(id, worker: 9, control: control)
        let bundle = store.stagingBundle(for: id)
        #expect(
            assignment.spec.discDrives == [
                DiscDrive(disc: bundle.answerFile, isRequired: true),
                DiscDrive(disc: bundle.installationMedia, isRequired: true),
            ])
        #expect(assignment.spec.disks.count == 1)
        try await supervisor.report(.running, detail: nil, for: id)

        store.setConsole("BdsDxe: loading Boot0080 \"Windows Setup\" \(Self.setupPath)\r\n" + Self.startsSetup, of: id)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await state(of: "win", in: supervisor) == .inProgress(step: .installingWindows, job: nil))

        // Setup shuts the machine down when it is done, and the worker quits.
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(9)
        let machine = try await creation.value
        #expect(machine.operatingSystem == .windows)
        #expect(await store.configurations[machine.id] == machine)
        #expect(await store.staged.isEmpty)
        #expect(try await supervisor.virtualMachines().map(\.state) == [.stopped])
        #expect(control.performed.isEmpty)
    }

    // The worker turns its machine off when asked and quits.
    func exitsOnPowerOff(_ worker: Int32 = 9) {
        control.onPowerOff = { [launcher] in launcher.exit(worker) }
    }

    @Test func keepsAWindowsCreationWhoseFirmwareNeverStartsSetup() async throws {
        let supervisor = makeSupervisor(setupBootTimeout: .milliseconds(200))
        exitsOnPowerOff()
        let creation = try createWindows(in: supervisor)
        let id = try await launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: id)

        await #expect(throws: ServiceError.installationFailed("The firmware did not start Windows Setup.")) {
            try await creation.value
        }
        #expect(control.powerOffCount == 1 && control.stopCount == 0 && launcher.forceTerminated.isEmpty)
        #expect(control.performed.isEmpty)
        #expect(try await supervisor.virtualMachines().isEmpty)
        #expect(
            try await supervisor.creations().map(\.state) == [
                .interrupted(
                    .failed(ServiceError.installationFailed("The firmware did not start Windows Setup.").explanation))
            ])
        #expect(await store.discardedInstallationFiles.isEmpty, "a firmware that said nothing keeps the copy")
    }

    // An ISO for x64 PCs: the file is the wrong one, which goes, and the creation waits for another (ADR-0104).
    static let cannotStartSetup = ServiceError.installationMediaRefused(
        creation: "win", file: "Win11_Arm64.iso", .setupDidNotStart("Not Found"))

    @Test func failsAWindowsCreationWhoseFirmwareCannotLoadSetup() async throws {
        let supervisor = makeSupervisor()
        exitsOnPowerOff()
        let creation = try createWindows(in: supervisor)
        let id = try await launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: id)

        store.setConsole("BdsDxe: failed to load Boot0080 \"Windows Setup\" \(Self.setupPath): Not Found\r\n", of: id)

        await #expect(throws: Self.cannotStartSetup) { try await creation.value }
        #expect(control.powerOffCount == 1 && launcher.forceTerminated.isEmpty)
        #expect(
            try await supervisor.creations().map(\.state) == [.interrupted(.failed(Self.cannotStartSetup.explanation))])
        let refused = try #require(try await supervisor.creations().first?.creation)
        #expect(!refused.mediaStaged && refused.phase == .copy && refused.needsInstallationFile)
        #expect(await store.discardedInstallationFiles == [refused.id])
    }

    // A loader that started returns to the firmware when it fails, which then boots the next option.
    @Test func failsAWindowsCreationWhoseSetupLoaderReturns() async throws {
        let supervisor = makeSupervisor()
        exitsOnPowerOff()
        let creation = try createWindows(in: supervisor)
        let id = try await launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        store.setConsole(Self.startsSetup, of: id)
        try await Task.sleep(for: .milliseconds(300))

        store.setConsole(
            Self.startsSetup + "BdsDxe: failed to start Boot0080 \"Windows Setup\" \(Self.setupPath): Not Found\r\n",
            of: id)

        await #expect(throws: Self.cannotStartSetup) { try await creation.value }
        #expect(control.powerOffCount == 1 && launcher.forceTerminated.isEmpty)
        #expect(control.performed.isEmpty)
    }

    // The creation's set-up boot made the account (ADR-0080).
    @Test func aLibraryMachineStartsWithoutProvisioning() async throws {
        let supervisor = makeSupervisor()
        let machine = try await installMacOS(in: supervisor)

        _ = try await supervisor.startMachine(named: "mac")
        let assignment = try await supervisor.checkIn(machine.id, worker: 11, control: control)

        #expect(assignment.spec.provisioning == nil)
        #expect(assignment.installation == nil)
        #expect(try secrets.secret(for: machine.id.description) == "secret", "the password stays for signing in")
    }
}

// MARK: - Events, clones, owners, signing in (ADR-0033, ADR-0034, ADR-0035)

extension VirtualMachineSupervisorTests {
    func libraryMachine(_ supervisor: VirtualMachineSupervisor, name: String = "dev") async throws
        -> MachineConfiguration
    {
        try await supervisor.createMachine(
            MachineRequest(name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
    }

    func run(_ machine: MachineConfiguration, in supervisor: VirtualMachineSupervisor, worker: Int32 = 7) async throws {
        _ = try await supervisor.startMachine(named: machine.name)
        _ = try await supervisor.checkIn(machine.id, worker: worker, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
    }

    @Test func recordsStateChangesAndWhatWorkersSaw() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)
        try await supervisor.record(.loginScreen, for: machine.id)

        let events = try await supervisor.events(after: nil, of: machine.id.description, waiting: .zero)

        #expect(
            events.map(\.kind) == [
                .creationStarted, .created, .state(.starting, detail: nil), .state(.running, detail: nil), .loginScreen,
            ])
        #expect(events.map(\.sequence) == [1, 2, 3, 4, 5])
        #expect(try await supervisor.events(after: 5, of: nil, waiting: .milliseconds(50)).isEmpty)
        let log = try await supervisor.log(.events, of: "dev", limit: 4096)
        #expect(log.contains("the login screen shows"))
    }

    @Test func waitsForTheNextEvent() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)

        let waiting = Task { try await supervisor.events(after: 4, of: machine.id.description, waiting: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        try await supervisor.record(.agentLost, for: machine.id)

        #expect(try await waiting.value.map(\.kind) == [.agentLost])
    }

    @Test func clonesAStoppedMachineAndARunningOne() async throws {
        let supervisor = makeSupervisor()
        let source = try await libraryMachine(supervisor)

        let stopped = try await supervisor.clone(CloneRequest(source: "dev", name: "copy"))
        #expect(stopped.origin?.machine == source.id)
        #expect(await store.clones.last?.files == nil)

        try await run(source, in: supervisor)
        let running = try await supervisor.clone(CloneRequest(source: "dev", name: "live"))
        #expect(running.origin?.machine == source.id)
        #expect(control.snapshots.count == 1, "the running machine's disks are cloned while it is paused")
        #expect(await store.clones.last?.files != nil)
    }

    // `vm stop` returns at once: a clone right after it finds the source stopping, and says so, not that it starts.
    @Test func refusesToCloneAStoppingMachineAsStopping() async throws {
        let supervisor = makeSupervisor()
        let source = try await libraryMachine(supervisor)
        try await run(source, in: supervisor)
        try await supervisor.stop(source.id)

        await #expect(throws: ServiceError.machineStopping(source.name)) {
            try await supervisor.clone(CloneRequest(source: "dev", name: "copy"))
        }
        #expect(ServiceError.machineStopping(source.name).description.contains("is stopping"))
        #expect(control.snapshots.isEmpty)
        #expect(await store.clones.isEmpty)
    }

    // Each hold of a running machine costs it a pause, so a name the clone cannot have is refused before one.
    @Test func refusesARunningClonesNameBeforeHoldingTheSource() async throws {
        let supervisor = makeSupervisor()
        let source = try await libraryMachine(supervisor)
        try await run(source, in: supervisor)

        await #expect(throws: ServiceError.invalidMachineName(MachineRequestProblem(.name, .name(.separator)))) {
            try await supervisor.clone(CloneRequest(source: "dev", name: "clone/A1"))
        }
        await #expect(throws: ServiceError.machineExists("dev")) {
            try await supervisor.clone(CloneRequest(source: "dev", name: "dev"))
        }

        #expect(control.snapshots.isEmpty)
        #expect(await store.clones.isEmpty)
    }

    @Test func clonesASnapshot() async throws {
        let supervisor = makeSupervisor()
        _ = try await libraryMachine(supervisor)
        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)

        let clone = try await supervisor.clone(CloneRequest(source: "dev", snapshot: "clean", name: "copy"))

        #expect(clone.origin?.snapshot == "clean")
        #expect(await store.clones.last?.files?.url.lastPathComponent == snapshot.id.uuidString)
    }

    @Test func deletesAnEphemeralCloneOnceItStops() async throws {
        let supervisor = makeSupervisor()
        _ = try await libraryMachine(supervisor)
        let clone = try await supervisor.clone(CloneRequest(source: "dev", name: "scratch", isEphemeral: true))
        try await run(clone, in: supervisor, worker: 8)

        try await supervisor.report(.stopped, detail: nil, for: clone.id)
        launcher.exit(8)

        // The record goes after the library's delete, which writes OSMates' ssh_config once the bundle is gone.
        try await eventually { try await supervisor.virtualMachines().map(\.name) == ["dev"] }
        #expect(await store.configurations[clone.id] == nil)
    }

    // Its worker may still hold the clone's files, which APFS would then free at its exit, outside the trash.
    @Test func deletesAThrowawayCloneOnceItsWorkerEnds() async throws {
        let supervisor = makeSupervisor()
        _ = try await libraryMachine(supervisor)
        let clone = try await supervisor.clone(CloneRequest(source: "dev", name: "scratch", isEphemeral: true))
        try await run(clone, in: supervisor, worker: 8)

        try await supervisor.report(.stopped, detail: nil, for: clone.id)
        try await eventually { launcher.exitWaits == 1 }
        #expect(await store.configurations[clone.id] != nil, "the worker still runs")

        launcher.exit(8)
        try await eventually { await store.configurations[clone.id] == nil }
    }

    @Test func deletesAThrowawayCloneWhoseWorkerDoesNotEnd() async throws {
        let supervisor = makeSupervisor(workerExit: .milliseconds(200))
        _ = try await libraryMachine(supervisor)
        let clone = try await supervisor.clone(CloneRequest(source: "dev", name: "scratch", isEphemeral: true))
        try await run(clone, in: supervisor, worker: 8)

        try await supervisor.report(.stopped, detail: nil, for: clone.id)

        try await eventually(every: .milliseconds(10)) {
            await store.configurations[clone.id] == nil
        }
        #expect(await store.configurations[clone.id] == nil)
    }

    // On either engine, a worker may still hold the disk image of the machine it reported stopped.
    @Test func deletesAStoppedMachineOnceItsWorkerEnds() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor, worker: 8)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)

        let deletion = Task { try await supervisor.deleteMachine(named: "dev") }
        try await eventually { launcher.exitWaits == 1 }
        #expect(await store.configurations[machine.id] != nil, "the worker still runs")

        launcher.exit(8)
        try await deletion.value
        #expect(await store.configurations[machine.id] == nil)
    }

    // A worker that keeps its window after the stop let go of the machine then; a delete later does not wait for it. The
    // supervisor's clock moves only as the test moves it.
    @Test func deletesAMachineWhoseWorkerKeepsItsWindowWithoutWaitingPastTheStop() async throws {
        let clock = ManualClock()
        let supervisor = makeSupervisor(workerExit: .milliseconds(500), clock: clock)
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor, worker: 8)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        clock.advance(by: .milliseconds(600))

        let started = clock.now
        try await supervisor.deleteMachine(named: "dev")

        #expect(started.duration(to: clock.now) < .milliseconds(300))
        #expect(await store.configurations[machine.id] == nil)
        #expect(launcher.isRunning(8))
    }

    // A start from the kept window, or any other work, would land in the bundle the delete then trashes.
    @Test func refusesWorkOnAMachineWhileItsDeleteWaitsForTheWorker() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        try await run(machine, in: supervisor, worker: 8)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        let deletion = Task { try await supervisor.deleteMachine(named: "dev") }
        try await eventually { launcher.exitWaits == 1 }
        let refusal = ServiceError.machineBeingDeleted("dev")

        await #expect(throws: refusal) { try await supervisor.startMachine(named: "dev") }
        await #expect(throws: refusal) { try await supervisor.start(library.spec(for: machine)) }
        await #expect(throws: refusal) { try await supervisor.compactDisk(named: "dev", job: JobID()) { _ in } }
        await #expect(throws: refusal) {
            try await supervisor.clone(CloneRequest(source: "dev", name: "copy"))
        }
        await #expect(throws: refusal) {
            try await supervisor.createSnapshot(of: "dev", named: nil, includingMemory: false)
        }
        await #expect(throws: refusal) { try await supervisor.revert("dev", to: "clean") }
        await #expect(throws: refusal) { try await supervisor.deleteMachine(named: "dev") }
        #expect(launcher.launched == [machine.id])
        #expect(await store.compactions.isEmpty)
        #expect(await store.clones.isEmpty)
        #expect(await store.configurations[machine.id] != nil, "the worker still runs")

        launcher.exit(8)
        try await deletion.value
        #expect(await store.configurations[machine.id] == nil)
        #expect(try await supervisor.virtualMachines().isEmpty)
        #expect(refusal.description == "dev is being deleted.")
    }

    @Test func refusesToStartAThrowawayCloneWhileItWaitsForItsWorker() async throws {
        let supervisor = makeSupervisor()
        _ = try await libraryMachine(supervisor)
        let clone = try await supervisor.clone(CloneRequest(source: "dev", name: "scratch", isEphemeral: true))
        try await run(clone, in: supervisor, worker: 8)
        try await supervisor.report(.stopped, detail: nil, for: clone.id)
        try await eventually { launcher.exitWaits == 1 }

        await #expect(throws: ServiceError.machineBeingDeleted("scratch")) {
            try await supervisor.startMachine(named: "scratch")
        }
        #expect(launcher.launched == [clone.id])

        launcher.exit(8)
        try await eventually { await store.configurations[clone.id] == nil }
    }

    // Only a worker's report could run it again meanwhile; what runs when the wait ends is not deleted.
    @Test func keepsAMachineRunningAgainWhenItsDeleteStopsWaiting() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor, worker: 8)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        let deletion = Task { try await supervisor.deleteMachine(named: "dev") }
        try await eventually { launcher.exitWaits == 1 }

        _ = try await supervisor.rejoin(
            MachineAssignment(spec: library.spec(for: machine)), state: .running, worker: 9, control: control)
        launcher.exit(8)

        await #expect(throws: ServiceError.machineRunning("dev")) { try await deletion.value }
        #expect(await store.configurations[machine.id] != nil)
        #expect(try await supervisor.virtualMachines().first?.state == .running)
    }

    @Test func stopsAnOwnedCloneWhenItsOwnerExits() async throws {
        let supervisor = makeSupervisor()
        _ = try await libraryMachine(supervisor)
        let clone = try await supervisor.clone(
            CloneRequest(source: "dev", name: "owned", isEphemeral: true, ownerProcess: 4242))
        try await run(clone, in: supervisor, worker: 8)
        #expect(clone.owner?.processIdentifier == 4242)

        processes.exit(4242)

        try await eventually(every: .milliseconds(10)) { control.stopCount != 0 }
        #expect(control.stopCount > 0)
    }

    @Test func stopsAnOwnedCloneWhoseOwnerExitedWhileItStarted() async throws {
        let supervisor = makeSupervisor()
        _ = try await libraryMachine(supervisor)
        let clone = try await supervisor.clone(CloneRequest(source: "dev", name: "owned", ownerProcess: 4242))
        _ = try await supervisor.startMachine(named: "owned")

        processes.exit(4242)
        try await Task.sleep(for: .milliseconds(50))
        #expect(control.stopCount == 0, "no worker has checked in yet")
        _ = try await supervisor.checkIn(clone.id, worker: 8, control: control)

        try await eventually(every: .milliseconds(10)) { control.stopCount != 0 }
        #expect(control.stopCount > 0)
    }

    @Test func refusesAnOwnerThatIsNotRunning() async throws {
        let supervisor = makeSupervisor()
        _ = try await libraryMachine(supervisor)

        await #expect(throws: ServiceError.self) {
            try await supervisor.clone(CloneRequest(source: "dev", name: "orphan", ownerProcess: 1))
        }
    }

    @Test func deletesEphemeralMachinesNoWorkerRejoinedAfterARestart() async throws {
        let first = makeSupervisor()
        _ = try await libraryMachine(first)
        let clone = try await first.cloneMachine(CloneRequest(source: "dev", name: "left", isEphemeral: true))

        let restarted = makeSupervisor()
        await restarted.resume()

        try await eventually(every: .milliseconds(10)) {
            await store.configurations[clone.id] == nil
        }
        #expect(await store.configurations[clone.id] == nil)
    }

    func windowsMachine(_ supervisor: VirtualMachineSupervisor) async throws -> MachineConfiguration {
        let creation = try createWindows(in: supervisor)
        let id = try await launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        store.setConsole(Self.startsSetup, of: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(9)
        return try await creation.value
    }

    static let windowsSignIn: [InputAction] = [
        .press(Keystroke(.control)), .press(Keystroke(.a, modifiers: [.control])), .type("secret"),
        .press(Keystroke(.return)),
    ]

    // The guest signs in once Return follows the password, as its login screen does, so the verification's first read
    // sees it, however late a busy runner gets there.
    func signsInOnReturn() {
        let guest = control.guest
        control.onPerform = { actions in
            if actions.contains(.press(Keystroke(.return))) {
                guest.session = GuestSessionState(isGraphical: true, user: "me", isLocked: false)
            }
        }
    }

    @Test func signsInWithThePasswordFromTheKeychain() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        signsInOnReturn()
        let before = control.performed.count
        let waits = control.displayWaits.count

        let verification = try await supervisor.signIn("win", assumingLocked: false)

        #expect(verification.status == .verified)
        #expect(Array(control.performed.dropFirst(before)) == Self.windowsSignIn)
        #expect(Set(control.performers) == [.osmatesd])
        #expect(!verification.evidence.contains("secret"))
        // The agent says where the keys go, so no frame is waited for.
        #expect(control.guest.loginFocusWaits == [.milliseconds(20)])
        #expect(control.displayWaits.count == waits)
    }

    // Control lifts the curtain, and one sent to the black screen is lost, so each round presses it again.
    @Test func pressesControlUntilThePasswordBoxHasTheKeyboard() async throws {
        // Bounds past the suite's limit, so the password box ends the rounds and the sign-in ends the check.
        let supervisor = makeSupervisor(signInVerification: .seconds(3600), signInFocus: .seconds(3600))
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        control.guest.setLoginFocus([.nothing, .nothing, .passwordBox])
        signsInOnReturn()
        let before = control.performed.count

        let verification = try await supervisor.signIn("win", assumingLocked: false)

        #expect(verification.status == .verified)
        #expect(
            Array(control.performed.dropFirst(before))
                == [.press(Keystroke(.control)), .press(Keystroke(.control))] + Self.windowsSignIn)
        #expect(control.guest.loginFocusWaits.count == 3)
    }

    @Test func typesNothingWhileThePasswordBoxNeverHasTheKeyboard() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        control.guest.setLoginFocus([.nothing])
        let before = control.performed.count

        let started = ContinuousClock.now
        let verification = try await supervisor.signIn("win", assumingLocked: false)

        #expect(verification.status == .unverified)
        #expect(
            verification.evidence
                == "Nothing was typed: Windows' login screen did not give its password box the keyboard within 1 "
                + "second; try again.")
        #expect(Set(control.performed.dropFirst(before)) == [.press(Keystroke(.control))])
        #expect(ContinuousClock.now - started < .seconds(3), "the bound of 500 ms and a round")
        #expect(control.guest.loginFocusWaits.allSatisfy { $0 <= .milliseconds(20) })
    }

    @Test func aGuestThatAnswersEarlyDoesNotSetThePace() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        control.guest.setLoginFocus([.nothing], atOnce: true)
        let before = control.performed.count

        let started = ContinuousClock.now
        let verification = try await supervisor.signIn("win", assumingLocked: false)

        #expect(verification.status == .unverified)
        #expect(ContinuousClock.now - started >= .milliseconds(500))
        let presses = control.performed.dropFirst(before)
        #expect(Set(presses) == [.press(Keystroke(.control))])
        #expect(presses.count <= 500 / 20 + 1, "a press each round of 20 ms within 500 ms, not \(presses.count)")
    }

    // After a refused password LogonUI's OK has the keyboard, and a Return on a guess would dismiss what it says.
    @Test func typesNothingWhileAnotherControlKeepsTheKeyboard() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        control.guest.setLoginFocus([.otherControl])
        let before = control.performed.count

        let verification = try await supervisor.signIn("win", assumingLocked: false)

        #expect(verification.status == .unverified)
        #expect(verification.evidence.hasPrefix("Nothing was typed: another control of Windows' login screen kept"))
        #expect(verification.evidence.hasSuffix("dismiss it, then sign in again."))
        #expect(Set(control.performed.dropFirst(before)) == [.press(Keystroke(.control))])
    }

    // A password typed into a user name box would show as the name, so a sign-in waits for the password box alone.
    @Test func typesNoPasswordIntoAUserNameBox() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        control.guest.setLoginFocus([.textBox], atOnce: true)
        let before = control.performed.count

        let verification = try await supervisor.signIn("win", assumingLocked: false)

        #expect(verification.status == .unverified)
        #expect(
            verification.evidence
                == "Nothing was typed: another text box of Windows' login screen, as a user name box, kept the "
                + "keyboard for 1 second; type into it and press Tab, then sign in again.")
        #expect(Set(control.performed.dropFirst(before)) == [.press(Keystroke(.control))])
    }

    // Someone signs in, or the login screen goes.
    @Test(arguments: [
        (
            GuestSessionState(isGraphical: true, user: "me", isLocked: false),
            Verification(.verified, "me is already signed in.")
        ),
        (
            GuestSessionState(isGraphical: true),
            Verification(.unverified, "Nothing was typed: the guest shows no login screen yet; try again soon.")
        ),
    ])
    func stopsWaitingOnceTheLoginScreenGoes(to session: GuestSessionState, _ expected: Verification) async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        control.guest.setLoginFocus([.nothing])
        // The first round's Control, as a person who signs in at the screen meanwhile.
        let guest = control.guest
        control.onPerform = { actions in
            if actions == [.press(Keystroke(.control))] { guest.session = session }
        }
        let before = control.performed.count

        let verification = try await supervisor.signIn("win", assumingLocked: false)

        #expect(verification == expected)
        #expect(Set(control.performed.dropFirst(before)) == [.press(Keystroke(.control))])
    }

    @Test func aFailedFocusReadTypesNothing() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        let failure = ServiceError.guestAgentUnavailable("The connection is closed.")
        control.guest.setLoginFocus([], failure: failure)
        let before = control.performed.count

        await #expect(throws: failure) { try await supervisor.signIn("win", assumingLocked: false) }
        #expect(Array(control.performed.dropFirst(before)) == [.press(Keystroke(.control))])
    }

    // Another read of the login screen runs in the guest, as one an agent's session asked for.
    @Test func aBusyAgentTypesNothing() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        let failure = ServiceError.guestAgentBusy("another read of the login screen is running")
        control.guest.setLoginFocus([], failure: failure)
        let before = control.performed.count

        await #expect(throws: failure) { try await supervisor.signIn("win", assumingLocked: false) }
        #expect(!control.performed.dropFirst(before).contains(.type("secret")))
    }

    func macOSMachine() async throws -> MachineConfiguration {
        let machine = MachineConfiguration(
            name: "mac", operatingSystem: .macOS, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2), account: GuestAccount(user: "me"))
        try await store.update(machine)
        try secrets.store("secret", for: machine.id.description)
        return machine
    }

    // macOS has no LogonUI to ask, so the screen's frames set the pace.
    @Test func signsInToMacOSAfterTheScreenStandsStill() async throws {
        let supervisor = makeSupervisor()
        let machine = try await macOSMachine()
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        signsInOnReturn()
        let before = control.performed.count
        let waits = control.displayWaits.count
        let frame = try await control.displayState().frame

        let verification = try await supervisor.signIn("mac", assumingLocked: false)

        #expect(verification.status == .verified)
        #expect(
            Array(control.performed.dropFirst(before))
                == [.press(Keystroke(.control)), .type("secret"), .press(Keystroke(.return))])
        let still = DisplayCondition.stable(quiet: .milliseconds(1))
        let expected: [FakeMachineControl.DisplayWaitRecord] = [
            .init(condition: still, afterActions: before),
            .init(condition: .changed(since: frame), afterActions: before + 1),
            .init(condition: still, afterActions: before + 1),
        ]
        #expect(Array(control.displayWaits.dropFirst(waits)) == expected)
        #expect(control.guest.loginFocusWaits.isEmpty)
    }

    // An imported machine before its agent is installed: typed after the frames, without the guest's word (ADR-0117).
    @Test func aWindowsGuestWithoutAnAgentKeepsTheFrameWaits() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.disconnect()
        let before = control.performed.count
        let waits = control.displayWaits.count

        let verification = try await supervisor.signIn("win", assumingLocked: false)

        #expect(
            verification
                == Verification(.unverified, "The password was typed; the guest agent cannot tell who is signed in."))
        #expect(
            Array(control.performed.dropFirst(before))
                == [.press(Keystroke(.control)), .type("secret"), .press(Keystroke(.return))])
        #expect(control.displayWaits.count == waits + 3)
        #expect(control.guest.loginFocusWaits.isEmpty)
    }

    @Test func reportsAFailedSignIn() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)

        #expect(try await supervisor.signIn("win", assumingLocked: false).status == .failed)
        try await supervisor.setPassword("new password", of: "win")
        #expect(secrets.keys == [machine.id.description])
    }

    // macOS does not tell whether its screen is locked, and a password typed at an unlocked one goes to an app.
    @Test func typesNothingOnAGuessThatTheScreenIsLocked() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true, user: "me", isLocked: nil)
        let before = control.performed.count

        let unasked = try await supervisor.signIn("win", assumingLocked: false)
        #expect(unasked.status == .unverified && unasked.evidence.hasPrefix("Nothing was typed"))
        #expect(control.performed.count == before)

        let asked = try await supervisor.signIn("win", assumingLocked: true)
        #expect(asked.status == .unverified && asked.evidence.hasPrefix("The password was typed"))
        #expect(control.performed.count == before + 4)

        control.guest.session = GuestSessionState(isGraphical: true, user: "me", isLocked: false)
        #expect(try await supervisor.signIn("win", assumingLocked: true).evidence == "me is already signed in.")
        #expect(control.performed.count == before + 4)
    }

    // Windows draws no login screen while it sets up new devices, so keys typed then reach nothing.
    @Test func typesNothingBeforeTheLoginScreenShows() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true)
        let before = control.performed.count

        let verification = try await supervisor.signIn("win", assumingLocked: true)

        #expect(verification.status == .unverified && verification.evidence.hasPrefix("Nothing was typed"))
        #expect(control.performed.count == before)
    }

    @Test func aLoginScreenThatGivesWayToAUserIsVerifiedWithoutTheLockState() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        let guest = control.guest
        control.onPerform = { actions in
            if actions.contains(.press(Keystroke(.return))) {
                guest.session = GuestSessionState(isGraphical: true, user: "me", isLocked: nil)
            }
        }

        let verification = try await supervisor.signIn("win", assumingLocked: false)

        #expect(verification == Verification(.verified, "The guest agent reports me signed in at the login screen."))
    }

    @Test func describesAMachine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        let stopped = try await supervisor.info(of: "dev")
        #expect(
            stopped.status.state == .stopped && stopped.configuration == MachineDetails(machine) && stopped.agent == nil
        )

        try await run(machine, in: supervisor)
        let running = try await supervisor.info(of: "dev")

        #expect(running.status.state == .running)
        var guest = running.agent?.guest
        guest?.time = nil
        #expect(guest == FakeGuestAgent.info)
        await #expect(throws: ServiceError.noSuchMachine("nope")) { try await supervisor.info(of: "nope") }
    }

    @Test func readsTheWorkersLogOfARunningMachine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        await #expect(throws: ServiceError.self) { try await supervisor.log(.worker, of: "dev", limit: 100) }

        try await run(machine, in: supervisor)

        #expect(try await supervisor.log(.worker, of: "dev", limit: 100) == "worker log")
        #expect(try await supervisor.log(.worker, of: "dev", limit: 3) == "log")
    }

    // MARK: - Display (ADR-0044)

    func configuration(of machine: MachineConfiguration) async throws -> MachineConfiguration {
        try #require(await store.configurations[machine.id])
    }

    func resize(
        _ supervisor: VirtualMachineSupervisor, _ name: String = "win", to width: Int, _ height: Int, scale: Int? = nil
    ) async throws -> DisplayResizeResult {
        try await supervisor.resizeDisplay(of: name, width: width, height: height, scale: scale)
    }

    @Test func forwardsAResizeToTheWorker() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)

        let result = try await resize(supervisor, to: 2560, 1600, scale: 2)

        #expect(result.outcome == .shown)
        #expect(control.displayResizes == [DisplaySpec(width: 2560, height: 1600, scale: 2)])
    }

    // Displays count from 0; one the machine lacks is refused before the worker hears of it (ADR-0226).
    @Test func refusesADisplayTheMachineLacks() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        for running in [false, true] {
            if running {
                try await run(machine, in: supervisor, worker: 11)
            }
            do {
                _ = try await supervisor.resizeDisplay(of: "win", display: 1, width: 2560, height: 1600, scale: nil)
                Issue.record("display 1 was not refused")
            } catch ServiceError.invalidInput(let reason) {
                #expect(reason == "The machine has one display, display 0; there is no display 1.")
            }
        }
        #expect(control.displayResizes.isEmpty)
    }

    @Test func keepsTheMachinesScaleWithoutOne() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)

        let result = try await resize(supervisor, to: 2560, 1600)

        #expect(result.display == DisplaySpec(width: 2560, height: 1600, scale: 2))
        #expect(control.displayResizes == [DisplaySpec(width: 2560, height: 1600, scale: 2)])
    }

    @Test func refusesSizesOutsideTheRule() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)

        for display in [
            DisplaySpec(width: 1601, height: 1000), DisplaySpec(width: 1920, height: 1200, scale: 2),
            DisplaySpec(width: 6016, height: 3384), DisplaySpec(width: 1920, height: 1200, scale: 3),
        ] {
            await #expect(throws: ServiceError.self) {
                try await resize(supervisor, to: display.width, display.height, scale: display.scale)
            }
        }
        #expect(control.displayResizes.isEmpty)
    }

    // The display a running machine shows or waits to show is the machine's, with its scale; one that failed is not.
    @Test func storesTheDisplayItAccepts() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)

        _ = try await resize(supervisor, to: 1920, 1200, scale: 1)
        #expect(try await configuration(of: machine).display == DisplaySpec(width: 1920, height: 1200))
        #expect(try await supervisor.info(of: "win").status.display == DisplaySpec(width: 1920, height: 1200))

        control.displayOutcomes = [.pending(reason: .noDesktop)]
        _ = try await resize(supervisor, to: 2880, 1800, scale: 2)
        #expect(try await configuration(of: machine).display == DisplaySpec(width: 2880, height: 1800, scale: 2))

        control.displayOutcomes = [.failed(reason: "Windows refused it")]
        _ = try await resize(supervisor, to: 2560, 1600)
        #expect(try await configuration(of: machine).display == DisplaySpec(width: 2880, height: 1800, scale: 2))
    }

    // Its status says what the display shows: the size it had until the guest shows the one that waited.
    @Test func showsAPendingSizeOnceTheGuestShowsIt() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.displayOutcomes = [.pending(reason: .noDesktop)]

        _ = try await resize(supervisor, to: 2560, 1600)
        #expect(
            try await supervisor.virtualMachines().first?.display == DisplaySpec(width: 2880, height: 1800, scale: 2))
        try await supervisor.record(.displayChanged(DisplaySpec(width: 2560, height: 1600, scale: 2)), for: machine.id)

        #expect(
            try await supervisor.virtualMachines().first?.display == DisplaySpec(width: 2560, height: 1600, scale: 2))
        #expect(try await configuration(of: machine).display == DisplaySpec(width: 2560, height: 1600, scale: 2))
    }

    // A size that lowers the scale is shown at it.
    @Test func showsTheSizeAtTheNewScale() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)

        _ = try await resize(supervisor, to: 1600, 1000, scale: 1)

        #expect(try await supervisor.virtualMachines().first?.display == DisplaySpec(width: 1600, height: 1000))
    }

    @Test func changesTheConfigurationOfAStoppedMachine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)

        let result = try await resize(supervisor, to: 1600, 1000, scale: 1)

        #expect(result.outcome == .pending(reason: .machineStopped))
        #expect(try await configuration(of: machine).display == DisplaySpec(width: 1600, height: 1000))
        #expect(control.displayResizes.isEmpty)
    }

    // A machine that ran and stopped keeps its record; a later resize without a scale keeps the one set meanwhile.
    @Test func changesTheRecordOfAMachineThatStopped() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)

        _ = try await resize(supervisor, to: 1920, 1200, scale: 1)
        #expect(try await supervisor.info(of: "win").status.display == DisplaySpec(width: 1920, height: 1200))
        _ = try await resize(supervisor, to: 2560, 1600)

        #expect(try await configuration(of: machine).display == DisplaySpec(width: 2560, height: 1600))
        #expect(try await supervisor.virtualMachines().first?.display == DisplaySpec(width: 2560, height: 1600))
    }

    @Test func persistsTheDisplayTheGuestShows() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)

        try await supervisor.record(.displayChanged(DisplaySpec(width: 2560, height: 1600, scale: 2)), for: machine.id)

        #expect(try await configuration(of: machine).display == DisplaySpec(width: 2560, height: 1600, scale: 2))
        #expect(try await supervisor.info(of: "win").status.display == DisplaySpec(width: 2560, height: 1600, scale: 2))
        // The settings change once the size is recorded, so that a Settings window reads it (ADR-0079).
        let events = try await supervisor.events(after: nil, of: machine.id.description, waiting: .zero)
        #expect(
            events.suffix(2).map(\.kind) == [
                .displayChanged(DisplaySpec(width: 2560, height: 1600, scale: 2)), .settingsChanged,
            ])
    }

    // A Settings window shows a size the CLI set (ADR-0079); one the guest refused changes nothing.
    @Test func aRecordedResizeIsASettingsChange() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        func changes() async throws -> Int {
            try await supervisor.events(after: nil, of: machine.id.description, waiting: .zero)
                .filter { $0.kind == .settingsChanged }.count
        }

        _ = try await resize(supervisor, to: 1600, 1000, scale: 1)
        #expect(try await changes() == 1)
        try await run(machine, in: supervisor, worker: 11)
        _ = try await resize(supervisor, to: 1920, 1200, scale: 1)
        #expect(try await changes() == 2)
        control.displayOutcomes = [.failed(reason: "Windows refused it")]
        _ = try await resize(supervisor, to: 2880, 1800, scale: 2)
        #expect(try await changes() == 2)
    }

    @Test func ignoresGuestSizesBelowTheWindowsFloor() async throws {
        let supervisor = makeSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)

        try await supervisor.record(.displayChanged(DisplaySpec(width: 1920, height: 1200, scale: 2)), for: machine.id)

        #expect(try await configuration(of: machine).display == DisplaySpec(width: 2880, height: 1800, scale: 2))
    }

    // A Virtualization.framework display changes size like any other; its window owns its scale (ADR-0048).
    @Test func resizesVirtualizationMachinesWithoutAScale() async throws {
        let supervisor = makeSupervisor()
        var request = MachineRequest(
            name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
        request.display = DisplaySpec(width: 1280, height: 800)
        _ = try await supervisor.createMachine(request)

        let stopped = try await resize(supervisor, "dev", to: 1600, 1000)

        #expect(stopped.outcome == .pending(reason: .machineStopped))
        #expect(try await supervisor.info(of: "dev").configuration?.display == DisplaySpec(width: 1600, height: 1000))
    }

    // The window made the Mac display for its screen; `vm resize` keeps that density.
    @Test func resizesAMacDisplayAtItsDensity() async throws {
        let supervisor = makeSupervisor()
        let spec = VirtualMachineSpec(
            name: "mac", cpuCount: 4, memorySize: 8 << 30,
            boot: .macOS(MacOSBoot(hardwareModel: URL(filePath: "/m/hw"), auxiliaryStorage: URL(filePath: "/m/aux"))),
            disks: [DiskSpec(image: URL(filePath: "/m/disk.img"))],
            display: DisplaySpec(width: 2880, height: 1800, scale: 2, pixelsPerInch: 220), guestSystem: .macOS)
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)

        _ = try await resize(supervisor, "mac", to: 2560, 1600)

        #expect(control.displayResizes == [DisplaySpec(width: 2560, height: 1600, scale: 2, pixelsPerInch: 220)])
    }

    // A Linux display's scale is the machine's, as Windows' is (ADR-0157).
    @Test func takesAScaleForALinuxMachine() async throws {
        let supervisor = makeSupervisor()
        var request = MachineRequest(
            name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
        request.display = DisplaySpec(width: 1280, height: 800)
        _ = try await supervisor.createMachine(request)

        let stopped = try await resize(supervisor, "dev", to: 2560, 1600, scale: 2)

        #expect(stopped.outcome == .pending(reason: .machineStopped))
        #expect(
            try await supervisor.info(of: "dev").configuration?.display
                == DisplaySpec(width: 2560, height: 1600, scale: 2))
        await #expect(throws: ServiceError.self) {
            try await resize(supervisor, "dev", to: 2560, 1601, scale: 2)
        }
    }

    @Test func refusesAScaleForAMacDisplay() async throws {
        let supervisor = makeSupervisor()
        let spec = VirtualMachineSpec(
            name: "mac", cpuCount: 4, memorySize: 8 << 30,
            boot: .macOS(MacOSBoot(hardwareModel: URL(filePath: "/m/hw"), auxiliaryStorage: URL(filePath: "/m/aux"))),
            disks: [DiskSpec(image: URL(filePath: "/m/disk.img"))],
            display: DisplaySpec(width: 2880, height: 1800, scale: 2, pixelsPerInch: 220), guestSystem: .macOS)
        _ = try await supervisor.start(spec)

        await #expect(
            throws: ServiceError.invalidInput(
                "mac is a macOS machine, whose window sets its scale; resize it without a scale.")
        ) {
            try await resize(supervisor, "mac", to: 1440, 900, scale: 1)
        }
    }

    // MARK: - Paused for disk space (ADR-0046)

    static let fullVolume =
        "the volume holding /Volumes/Full/disk.img is full; the machine continues once there is room"

    @Test func stopsAPausedMachine() async throws {
        let supervisor = makeSupervisor()
        let spec = try await runningMachine(supervisor)
        try await supervisor.report(.paused, detail: Self.fullVolume, for: spec.id)

        try await supervisor.stop(spec.id)

        #expect(control.stopCount == 1)
        #expect(try await supervisor.virtualMachines().first?.state == .stopping)
    }

    @Test func showsWhyAMachineIsPaused() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)
        try await supervisor.report(.paused, detail: Self.fullVolume, for: machine.id)

        let listed = try #require(try await supervisor.virtualMachines().first)
        #expect(listed.state == .paused && listed.detail == Self.fullVolume)
        let info = try await supervisor.info(of: "dev")
        #expect(info.status.state == .paused && info.status.detail == Self.fullVolume)
        #expect(info.agent != nil)
        let events = try await supervisor.events(after: nil, of: machine.id.description, waiting: .zero).map(\.kind)
        #expect(events.contains(.state(.paused, detail: Self.fullVolume)))
        #expect(try await supervisor.log(.worker, of: "dev", limit: 100) == "worker log")
    }

    @Test func showsTheScreenOfAPausedMachine() async throws {
        let supervisor = makeSupervisor()
        let spec = try await runningMachineWithDisplay(supervisor)
        try await supervisor.report(.paused, detail: Self.fullVolume, for: spec.id)

        #expect(try await supervisor.screenshot(of: spec.id).width == 1024)
        #expect(try await supervisor.displayState(of: spec.id).width == 1024)
        let paused = ServiceError.machinePaused(spec.name, Self.fullVolume)
        await #expect(throws: paused) { try await supervisor.perform([.type("a")], on: spec.id) }
        await #expect(throws: paused) {
            try await supervisor.waitForDisplay(
                of: spec.id, until: .stable(quiet: .milliseconds(10)), timeout: .seconds(1))
        }
        #expect(control.performed.isEmpty && control.displayWaits.isEmpty)
    }

    @Test func refusesGuestCommandsWhilePaused() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)
        try await supervisor.report(.paused, detail: Self.fullVolume, for: machine.id)
        let paused = ServiceError.machinePaused(machine.name, Self.fullVolume)

        await #expect(throws: paused) { try await supervisor.guest(.info, in: machine.id) }
        // The worker refuses a snapshot while its host holds the guest.
        control.snapshotRefusal = paused
        await #expect(throws: paused) {
            try await supervisor.createSnapshot(of: "dev", named: nil, includingMemory: false)
        }
        await #expect(throws: paused) { try await supervisor.clone(CloneRequest(source: "dev", name: "copy")) }
        #expect(control.guest.commands.isEmpty && control.snapshots.isEmpty)
        #expect(try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).isEmpty)
        #expect(await store.clones.isEmpty)
        #expect(paused.description.contains(Self.fullVolume))
    }

    // MARK: - The person's pause (ADR-0048)

    @Test func forwardsPauseAndResume() async throws {
        let supervisor = makeSupervisor()
        let spec = try await runningMachine(supervisor)

        try await supervisor.pause(spec.id)
        try await supervisor.report(.paused, detail: PauseReason.person.description, for: spec.id)
        try await supervisor.resume(spec.id)

        #expect(control.pauseCalls == ["pause", "resume"])
    }

    @Test func refusesPauseOfAMachineThatIsNotRunning() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)

        await #expect(throws: ServiceError.unknownMachine(machine.id)) { try await supervisor.pause(machine.id) }
        #expect(control.pauseCalls.isEmpty)
    }

    @Test func refusesResumeOfARunningMachine() async throws {
        let supervisor = makeSupervisor()
        let spec = try await runningMachine(supervisor)

        await #expect(throws: ServiceError.notPaused(spec.name)) { try await supervisor.resume(spec.id) }
        #expect(control.pauseCalls.isEmpty)
    }

    // The worker knows the reason, and refuses to lift the host's hold.
    @Test func forwardsResumeOfAPausedMachine() async throws {
        let supervisor = makeSupervisor()
        let spec = try await runningMachine(supervisor)
        try await supervisor.report(.paused, detail: Self.fullVolume, for: spec.id)
        control.pauseRefusal = ServiceError.notPausedByPerson(spec.name, Self.fullVolume)

        await #expect(throws: ServiceError.notPausedByPerson(spec.name, Self.fullVolume)) {
            try await supervisor.resume(spec.id)
        }
        #expect(control.pauseCalls == ["resume"])
    }

    // A guest the person paused cannot write what it holds; the worker says the snapshot is crash-consistent.
    @Test func snapshotsAMachineThePersonPaused() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)
        try await supervisor.report(.paused, detail: PauseReason.person.description, for: machine.id)

        let snapshot = try await supervisor.createSnapshot(of: "dev", named: "paused", includingMemory: false)

        #expect(control.snapshots.count == 1)
        #expect(
            try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).map(\.record.name) == ["paused"]
        )
        #expect(snapshot.name == "paused")
    }

    // Its output and its end come once the machine continues.
    @Test func letsAProcessThatRunsWaitForTheGuest() async throws {
        let supervisor = makeSupervisor()
        let spec = try await runningMachine(supervisor)
        control.guest.endless = ["cat"]
        let followed = try await supervisor.startFollowing(
            GuestProcessRequest(["cat"], takesInput: true), in: spec.id, machine: spec.name)
        let process = try #require((followed.channel as? ServiceProcessChannel)?.process)
        try await supervisor.report(.paused, detail: Self.fullVolume, for: spec.id)

        #expect(
            try await supervisor.writeInput(Data("a".utf8), at: 0, closing: false, to: process, waiting: .zero) == 1)
        let output = try await supervisor.readOutput(
            .standardOutput, of: process, at: 0, length: 16, waiting: .zero)
        #expect(output.data.isEmpty && !output.isEnd)
        #expect(try await supervisor.waitForProcess(process, upTo: .zero).isRunning)
        try await supervisor.signalProcess(process, with: .terminate)
        #expect(control.guest.signals(of: process.process) == [.terminate])
        try await supervisor.releaseProcess(process)
        #expect(control.guest.releasedProcesses == [process.process])
        await #expect(throws: ServiceError.machinePaused(spec.name, Self.fullVolume)) {
            try await supervisor.startFollowing(GuestProcessRequest(["true"]), in: spec.id, machine: spec.name)
        }
    }
}
