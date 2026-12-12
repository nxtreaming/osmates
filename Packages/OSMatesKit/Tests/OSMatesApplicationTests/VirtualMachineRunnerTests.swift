import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

@Suite(.timeLimit(.minutes(1))) struct VirtualMachineRunnerTests {
    let spec = Fixtures.spec()
    let engine = FakeEngine()

    // A snapshot says so after `snapshotShownAfter`, and a shutdown waits `snapshotWait` for one (ADR-0053).
    func makeRunner(
        _ coordinator: FakeWorkerCoordinator, guestAgentWait: Duration = .seconds(10),
        heartbeatTimeout: Duration = .milliseconds(200), heartbeatReplyDeadline: Duration = .seconds(5 * 60),
        agentUpdateWait: Duration = .seconds(10), pasteWait: Duration = .seconds(10),
        snapshotShownAfter: Duration = .seconds(30), snapshotWait: Duration = .seconds(1),
        answerWait: Duration = .seconds(1), startedProcessKept: Duration = GuestProcessLimits.keptUnasked,
        guestAgents: Result<[GuestAgentPackage], ServiceError> = .success(FakeGuestAgent.packages),
        capacity: (@Sendable (URL) throws -> LibraryVolume)? = nil,
        agentPointerLimit: Duration = InputAction.approachLimit, approachBudget: Duration = InputAction.approachBudget,
        approachWindow: Duration = InputAction.maximumTypingDuration, suspendFlush: Duration = .seconds(5),
        snapshotFlush: Duration = .seconds(2), videoRoomCheck: Duration = .seconds(10),
        videoEndLimit: Duration = .seconds(2), hostLocale: (any HostLocaleSource)? = nil,
        clock: any Clock<Duration> = SuspendingClock()
    ) -> VirtualMachineRunner {
        let timing = VirtualMachineRunner.Timing(
            guestAgentWait: guestAgentWait, heartbeatInterval: .milliseconds(20),
            heartbeatTimeout: heartbeatTimeout, heartbeatReplyDeadline: heartbeatReplyDeadline,
            answerWait: answerWait, startedProcessKept: startedProcessKept, agentLostAfter: .milliseconds(100),
            unresponsiveAfter: .milliseconds(200), agentUpdateWait: agentUpdateWait, pasteWait: pasteWait,
            snapshotShownAfter: snapshotShownAfter, snapshotWait: snapshotWait,
            agentPointerLimit: agentPointerLimit, approachBudget: approachBudget, approachWindow: approachWindow,
            suspendFlush: suspendFlush, snapshotFlush: snapshotFlush, startNetworkWindow: .zero,
            videoRoomCheck: videoRoomCheck, videoEndLimit: videoEndLimit, clock: clock)
        return VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)], timing: timing,
            guestAgents: guestAgents, workerLog: { "worker log" }, capacity: capacity, hostLocale: hostLocale)
    }

    @Test func checkInPassesTheWorkerProcessIdentifier() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let assignment = try await makeRunner(coordinator).checkIn()

        #expect(assignment.spec == spec)
        #expect(coordinator.checkIns == [77])
    }

    @Test func reportsRunningAndThenStoppedWhenTheGuestShutsDown() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)

        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }
        engine.machines.first?.finish(with: .stopped)
        await run.value

        #expect(coordinator.reportedStates == [.running, .stopped])
    }

    @Test func passesTheSharedNetworkLeaseToTheEngine() async throws {
        let lease = NetworkLease(networkName: "lab")
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec, sharedNetwork: lease))
        let runner = makeRunner(coordinator)

        let run = Task { await runner.run(MachineAssignment(spec: spec, sharedNetwork: lease)) }
        try await eventually { !engine.machines.isEmpty }
        #expect(engine.machines.first?.sharedNetwork == lease)
        engine.machines.first?.finish(with: .stopped)
        await run.value
    }

    @Test func reportsAFailureToBuildTheMachine() async {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        engine.fail(with: TestFailure())

        await makeRunner(coordinator).run(MachineAssignment(spec: spec))

        #expect(coordinator.reports == [.init(state: .failed, detail: "simulated failure")])
    }

    // After the start window the machine joins its network again (ADR-0109).
    @Test func reportsALostNetworkWithoutStopping() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)

        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }
        engine.machines.first?.emit(.networkLost("bridge removed"))
        try await eventually { coordinator.reports.count == 3 }
        engine.machines.first?.finish(with: .stopped)
        await run.value

        #expect(coordinator.reports[1] == .init(state: .running, detail: "Network connection lost: bridge removed"))
        #expect(coordinator.reports[2] == .init(state: .running, detail: "Joined the network again."))
        #expect(engine.machines.first?.reconnections == [nil])
    }

    // Without an agent the power button asks the guest (ADR-0049).
    @Test func shutDownAsksTheGuestFirst() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine { $0.isReachable = false }

        await runner.shutDown(timeout: .seconds(1))
        await run.value

        #expect(machine.stopRequests == 1 && machine.guest.powerOffs == 0)
        #expect(
            coordinator.reports == [
                .init(state: .running), .init(state: .stopping, detail: "Pressing the power button."),
                .init(state: .stopped),
            ])
    }

    @Test func shutDownStopsAGuestThatIgnoresTheRequest() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine { $0.isReachable = false }
        machine.ignoreStopRequests()

        await runner.shutDown(timeout: .milliseconds(200))
        await run.value

        #expect(await machine.isRunning == false)
        #expect(
            coordinator.reports.last
                == .init(
                    state: .stopped,
                    detail: "The guest did not shut down within 200 milliseconds, so the machine was turned off as "
                        + "by a power cut."))
        Self.expectNothingAfterTheFinalReport(coordinator)
    }

    @Test func rejoinTellsTheSupervisorTheCurrentState() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }

        await runner.rejoin()

        #expect(coordinator.rejoins.map(\.state) == [.running])
        #expect(coordinator.rejoins.map(\.worker) == [77])
        #expect(engine.machines.first?.reconnections.isEmpty == true)
        engine.machines.first?.finish(with: .stopped)
        await run.value
    }

    @Test func rejoinMovesTheMachineToTheNewSharedNetwork() async throws {
        let lease = NetworkLease(networkName: "lab")
        let replacement = NetworkLease(networkName: "lab")
        let assignment = MachineAssignment(spec: spec, sharedNetwork: lease)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        coordinator.replaceSharedNetwork(with: replacement)
        let runner = makeRunner(coordinator)
        let run = Task { await runner.run(assignment) }
        try await eventually { coordinator.reportedStates == [.running] }

        await runner.rejoin()
        await runner.rejoin()

        #expect(engine.machines.first?.reconnections == [replacement])
        #expect(coordinator.rejoins.map(\.sharedNetwork) == [lease, replacement])
        #expect(coordinator.reports.last?.detail == "Joined a new shared network after osmatesd restarted.")
        engine.machines.first?.finish(with: .stopped)
        await run.value
    }

    // ADR-0078, amended 2026-12-08.
    @Test func aSharedNetworkMadeAgainIsLeftThenJoinedUnderItsNewLease() async throws {
        let lease = NetworkLease(networkName: "lab")
        let replacement = NetworkLease(networkName: "lab")
        let assignment = MachineAssignment(spec: spec, sharedNetwork: lease)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        let runner = makeRunner(coordinator)
        let run = Task { await runner.run(assignment) }
        try await eventually { coordinator.reportedStates == [.running] }
        let machine = try #require(engine.machines.first)

        try await runner.leaveSharedNetwork()
        #expect(machine.linkSteps == ["leave"])
        #expect(machine.reconnections.isEmpty)
        try await runner.joinSharedNetwork(
            SharedNetworkJoin(network: "lab", uplink: .tunnel(interface: "utun4"), lease: replacement))

        #expect(machine.reconnections == [replacement])
        #expect(coordinator.reports.last?.detail == "Joined lab again, which now goes out through utun4, a tunnel.")
        try await runner.joinSharedNetwork(
            SharedNetworkJoin(network: "lab", uplink: .default, lease: lease, keptSubnet: false))
        #expect(machine.reconnections == [replacement, lease])
        #expect(
            coordinator.reports.last?.detail
                == "Joined lab again, which now goes out through the Mac's default route on a new subnet, so the "
                + "guest takes a new address.")
        machine.finish(with: .stopped)
        await run.value
    }

    // osmatesd sends the same failure at each read of the route until vmnet makes the network.
    @Test func aSharedNetworkThatWasNotMadeAgainIsReportedLostOnce() async throws {
        let assignment = MachineAssignment(spec: spec, sharedNetwork: NetworkLease(networkName: "lab"))
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        let runner = makeRunner(coordinator)
        let run = Task { await runner.run(assignment) }
        try await eventually { coordinator.reportedStates == [.running] }
        let machine = try #require(engine.machines.first)

        let failed = SharedNetworkJoin(network: "lab", uplink: .default, lease: nil, failure: "vmnet did not answer.")
        try await runner.leaveSharedNetwork()
        try await runner.joinSharedNetwork(failed)

        #expect(machine.reconnections.isEmpty)
        #expect(coordinator.reports.last?.detail == "Network connection lost: vmnet did not answer.")
        #expect(
            coordinator.events.contains {
                if case .networkChanged(.lost(let reason)) = $0 { reason == "vmnet did not answer." } else { false }
            })
        let reported = coordinator.reports.count
        try await runner.leaveSharedNetwork()
        try await runner.joinSharedNetwork(failed)
        #expect(coordinator.reports.count == reported)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func rejoinRetriesUntilTheSupervisorAnswers() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        coordinator.failNextRejoins(3)
        let runner = makeRunner(coordinator)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }

        await runner.rejoin()

        #expect(coordinator.rejoins.count == 4)
        engine.machines.first?.finish(with: .stopped)
        await run.value
    }

    @Test func rejoinGivesUpOnceTheMachineHasStopped() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }
        engine.machines.first?.finish(with: .stopped)
        await run.value

        coordinator.failNextRejoins(.max)
        await runner.rejoin()

        #expect(coordinator.rejoins.isEmpty)
    }

    // A daemon that restarts between the check-in and the machine's start learns of the machine (ADR-0010).
    @Test func rejoinsBeforeTheMachineIsMade() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)
        let assignment = try await runner.checkIn()
        engine.holdMachines()
        let run = Task { await runner.run(assignment) }
        try await eventually { engine.machinesBeingMade == 1 }

        await runner.rejoin()
        engine.releaseMachines()
        try await eventually { coordinator.reportedStates == [.running] }

        #expect(coordinator.rejoins.map(\.state) == [.starting])
        engine.machines.first?.finish(with: .stopped)
        await run.value
    }

    @Test func aMachineMadeAfterARejoinIsMadeOnTheNewSharedNetwork() async throws {
        let lease = NetworkLease(networkName: "lab")
        let replacement = NetworkLease(networkName: "lab")
        let assignment = MachineAssignment(spec: spec, sharedNetwork: lease)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        coordinator.replaceSharedNetwork(with: replacement)
        let runner = makeRunner(coordinator)
        _ = try await runner.checkIn()

        await runner.rejoin()
        let run = Task { await runner.run(assignment) }
        try await eventually { coordinator.reportedStates == [.running] }

        let machine = try #require(engine.machines.first)
        #expect(machine.sharedNetwork == replacement && machine.reconnections.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aMachineMadeDuringARejoinMovesToTheNewSharedNetwork() async throws {
        let lease = NetworkLease(networkName: "lab")
        let replacement = NetworkLease(networkName: "lab")
        let assignment = MachineAssignment(spec: spec, sharedNetwork: lease)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        coordinator.replaceSharedNetwork(with: replacement)
        let runner = makeRunner(coordinator)
        _ = try await runner.checkIn()
        engine.holdMachines()
        let run = Task { await runner.run(assignment) }
        try await eventually { engine.machinesBeingMade == 1 }

        await runner.rejoin()
        engine.releaseMachines()
        try await eventually { coordinator.reportedStates == [.running] }

        let machine = try #require(engine.machines.first)
        #expect(machine.sharedNetwork == lease && machine.reconnections == [replacement])
        machine.finish(with: .stopped)
        await run.value
    }

    // osmatesd answers each message on its own, so the report of a start during the rejoin can reach it before the
    // rejoin, which carries the state before the start.
    @Test func reportsAStateThatChangedDuringTheRejoinAgain() async throws {
        let (runner, machine, run, coordinator) = try await startingMachine()
        machine.runWhileHeld()
        coordinator.holdsRejoins = true
        let rejoin = Task { await runner.rejoin() }
        try await eventually { coordinator.rejoins.count == 1 }
        machine.releaseStart()
        try await eventually { coordinator.reportedStates == [.running] }

        coordinator.holdsRejoins = false
        await rejoin.value

        #expect(coordinator.rejoins.map(\.state) == [.starting])
        #expect(coordinator.reportedStates == [.running, .running])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func checkInHandsTheRunnerToTheSupervisor() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)

        _ = try await runner.checkIn()

        #expect(coordinator.control as? VirtualMachineRunner === runner)
    }

    @Test func forwardsScreenshotsAndInputToTheMachine() async throws {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }

        let screenshot = try await runner.screenshot(maxPixelSize: nil)
        try await runner.perform([.press(Keystroke(.return))], by: .agent)

        #expect(screenshot.width == 800)
        #expect(engine.machines.first?.performed == [.press(Keystroke(.return))])
        engine.machines.first?.finish(with: .stopped)
        await run.value
    }

    @Test func oneCallersInputFinishesBeforeTheNextStarts() async throws {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }
        let shiftClick: [InputAction] = [
            .keyDown(.shift), .click(at: DisplayPoint(x: 1, y: 1), button: .left, count: 1, modifiers: []),
            .keyUp(.shift),
        ]
        let typing: [InputAction] = [.press(Keystroke(.a)), .press(Keystroke(.b)), .press(Keystroke(.c))]

        async let first: Void = runner.perform(shiftClick, by: .agent)
        async let second: Void = runner.perform(typing, by: .agent)
        _ = try await (first, second)

        let performed = try #require(engine.machines.first).performed
        #expect(performed == shiftClick + typing || performed == typing + shiftClick)
        engine.machines.first?.finish(with: .stopped)
        await run.value
    }

    @Test func reportsEngineFailuresAsServiceErrors() async throws {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }

        await #expect(throws: ServiceError.self) { try await runner.screenshot(maxPixelSize: nil) }
        engine.machines.first?.finish(with: .stopped)
        await run.value
    }

    // MARK: - Guest agent

    func runningMachine(
        _ spec: VirtualMachineSpec? = nil, guestAgentWait: Duration = .seconds(10),
        heartbeatTimeout: Duration = .milliseconds(200), heartbeatReplyDeadline: Duration = .seconds(5 * 60),
        agentUpdateWait: Duration = .seconds(10), pasteWait: Duration = .seconds(10),
        snapshotShownAfter: Duration = .seconds(30), snapshotWait: Duration = .seconds(1),
        answerWait: Duration = .seconds(1), startedProcessKept: Duration = GuestProcessLimits.keptUnasked,
        guestAgents: Result<[GuestAgentPackage], ServiceError> = .success(FakeGuestAgent.packages),
        before start: @escaping @Sendable (FakeGuestAgent) -> Void = { _ in },
        capacity: (@Sendable (URL) throws -> LibraryVolume)? = nil,
        agentPointerLimit: Duration = InputAction.approachLimit, approachBudget: Duration = InputAction.approachBudget,
        approachWindow: Duration = InputAction.maximumTypingDuration, suspendFlush: Duration = .seconds(5),
        snapshotFlush: Duration = .seconds(2), videoRoomCheck: Duration = .seconds(10),
        videoEndLimit: Duration = .seconds(2), hostLocale: (any HostLocaleSource)? = nil,
        clock: any Clock<Duration> = SuspendingClock()
    ) async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator) {
        let spec = spec ?? self.spec
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(
            coordinator, guestAgentWait: guestAgentWait, heartbeatTimeout: heartbeatTimeout,
            heartbeatReplyDeadline: heartbeatReplyDeadline, agentUpdateWait: agentUpdateWait, pasteWait: pasteWait,
            snapshotShownAfter: snapshotShownAfter, snapshotWait: snapshotWait, answerWait: answerWait,
            startedProcessKept: startedProcessKept, guestAgents: guestAgents, capacity: capacity,
            agentPointerLimit: agentPointerLimit, approachBudget: approachBudget,
            approachWindow: approachWindow, suspendFlush: suspendFlush, snapshotFlush: snapshotFlush,
            videoRoomCheck: videoRoomCheck, videoEndLimit: videoEndLimit, hostLocale: hostLocale, clock: clock)
        engine.prepareGuest = start
        let made = engine.machines.count
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }
        // A test may run a second machine on the same engine.
        let machine = try #require(engine.machines.dropFirst(made).first)
        return (runner, machine, run, coordinator)
    }

    // Asks nothing: a loaded host connects the agent later than a short answer wait.
    func agentServes(_ runner: VirtualMachineRunner) async throws {
        try await eventually { (try? await runner.waitForAgent(upTo: .zero))?.agent != nil }
    }

    @Test func runsGuestRequestsOverOneAgentConnection() async throws {
        let (runner, machine, run, _) = try await runningMachine()

        var result = try await runner.guest(.info)
        _ = try await runner.guest(
            .writeFile(GuestFileWrite(path: "/tmp/note", offset: 0, data: Data("hi".utf8), truncates: true)))
        let chunk = try await runner.guest(.readFile(path: "/tmp/note", offset: 0, length: 10))

        // The guest's clock as it answered.
        if case .info(var info) = result {
            info.time = nil
            result = .info(info)
        }
        #expect(result == .info(FakeGuestAgent.info))
        #expect(chunk == .fileChunk(GuestFileChunk(data: Data("hi".utf8), isEnd: true)))
        #expect(machine.guestAgentConnections == 1)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func passesProcessRequestsToTheAgent() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        let process = GuestProcessID.makeProcess()

        let started = try await runner.guest(.startProcess(GuestProcessRequest(["true"]), id: process, again: false))
        let state = try await runner.guest(.waitForProcess(process: process, wait: .zero))
        _ = try await runner.guest(.signalProcess(process: process, signal: .terminate))
        _ = try await runner.guest(.releaseProcess(process: process))
        // Released before, or never held: nothing is left to release.
        #expect(try await runner.guest(.releaseProcess(process: process)) == .done)

        #expect(started == .process(GuestProcessStart(process: process, pid: 1001)))
        #expect(state == .processState(GuestProcessState(isRunning: false, exitCode: 0)))
        #expect(machine.guest.releasedProcesses == [process])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func waitsForTheAgentWhileTheGuestBoots() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        machine.refuseGuestAgentConnections(2)

        _ = try await runner.guest(.info)

        #expect(machine.guestAgentConnections >= 1)
        machine.finish(with: .stopped)
        await run.value
    }

    // A snapshot without memory has what the guest wrote only once the guest has written it to its disks; one with
    // memory too, so that its disks boot on their own should the memory not load (ADR-0079).
    @Test func flushesTheGuestsDisksBeforeASnapshot() async throws {
        let (runner, machine, run, _) = try await runningMachine(guestAgentWait: .milliseconds(100))
        let directory = URL(filePath: "/tmp/snapshot")
        try await eventually { await runner.agentStatus().guest != nil }

        #expect(try await runner.snapshot(into: directory, includingMemory: false).isWhole)
        #expect(machine.guest.diskFlushes == 1)
        #expect(try await runner.snapshot(into: directory, includingMemory: true).isWhole)
        #expect(machine.guest.diskFlushes == 2)
        #expect(!machine.guest.answered.contains("usb/controllers"), "the engine saves its own USB controller")

        machine.refuseGuestAgentConnections(.max)
        machine.guest.disconnect()
        #expect(try await runner.snapshot(into: directory, includingMemory: false).isWhole == false)
        #expect(machine.snapshots.map(\.includingMemory) == [false, true, false])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func givesUpOnAGuestWithoutAnAgent() async throws {
        let (runner, machine, run, _) = try await runningMachine(guestAgentWait: .milliseconds(100))
        // The monitor's connection still in its hello would come up after the agent has gone.
        try await eventually { await runner.agentStatus().guest != nil }
        machine.refuseGuestAgentConnections(.max)
        machine.guest.disconnect()

        await #expect {
            try await runner.guest(.info)
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
        let status = await runner.agentStatus()
        #expect(status.guest == nil && status.problem != nil)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func connectsAgainAfterTheConnectionCloses() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        _ = try await runner.guest(.info)
        // The worker's readiness check reads guest/info once for the clock it set and once for the address before it
        // asks for the guest's network (ADR-0078). The agent's status would read guest/info too.
        try await eventually { machine.guest.networkChecks.count == 1 }

        machine.guest.disconnect()
        _ = try await runner.guest(.info)

        #expect(machine.guestAgentConnections >= 2)
        // On the new connection the clock stays set, and the check reads the address once.
        try await eventually { machine.guest.networkChecks.count == 2 }
        #expect(machine.guest.infoRequests == 2 + 2 + 1)
        machine.finish(with: .stopped)
        await run.value
    }

    // Text arrives through the guest's clipboard and the paste shortcut, whatever the guest's keyboard layout.
    @Test(arguments: [false, true])
    func pastesThroughTheGuestClipboard(isMac: Bool) async throws {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        if isMac {
            spec.boot = .macOS(
                MacOSBoot(hardwareModel: URL(filePath: "/hw"), auxiliaryStorage: URL(filePath: "/aux")))
        }
        let (runner, machine, run, _) = try await runningMachine(spec)

        try await runner.perform([.type("a"), .paste("ä ü"), .press(Keystroke(.return))], by: .agent)

        #expect(machine.guest.clipboard == ["ä ü"])
        #expect(
            machine.performed == [
                .type("a"), .press(Keystroke(.v, modifiers: [isMac ? .command : .control])), .press(Keystroke(.return)),
            ])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aPasteWhileSignedOutSaysSo() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        machine.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)

        await #expect(throws: ServiceError.guestNotSignedIn(machine: nil, atScreen: nil)) {
            try await runner.perform([.paste("ä")], by: .agent)
        }
        #expect(machine.guest.clipboard.isEmpty && machine.performed.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    // The monitor turns the agent's heartbeat and what the screen shows into events.
    @Test func reportsWhatTheGuestShows() async throws {
        let (_, machine, run, coordinator) = try await runningMachine()

        try await eventually { coordinator.events.contains(.signedIn(user: "me")) }
        #expect(coordinator.events.first == .agentConnected(agent: "0.2.0 (aaaaaaaa)"))
        machine.guest.session = GuestSessionState(isGraphical: true, user: "me", isLocked: true, dialogs: [.elevation])
        try await eventually { coordinator.events.contains(.dialogShown(.elevation)) }
        #expect(coordinator.events.contains(.locked))
        machine.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        try await eventually { coordinator.events.contains(.loginScreen) }
        #expect(coordinator.events.contains(.dialogClosed(.elevation)))

        machine.refuseGuestAgentConnections(.max)
        machine.guest.disconnect()
        try await eventually { coordinator.events.contains(.agentLost) }
        try await eventually { coordinator.events.contains(.guestUnresponsive) }
        machine.refuseGuestAgentConnections(0)
        try await eventually {
            coordinator.events.filter { $0 == .agentConnected(agent: "0.2.0 (aaaaaaaa)") }.count == 2
        }
        machine.finish(with: .stopped)
        await run.value
    }

    // A display macOS does not draw tells nothing of the guest's screen, so it makes no guest unresponsive (ADR-0071).
    @Test func anUndrawnDisplayMakesNoGuestUnresponsive() async throws {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        let (_, machine, run, coordinator) = try await runningMachine(spec)
        try await eventually { machine.guest.answered.contains("session/state") }

        machine.undrawn = "The Mac's displays are asleep."
        machine.refuseGuestAgentConnections(.max)
        machine.guest.disconnect()
        try await eventually { coordinator.events.contains(.agentLost) }
        try await Task.sleep(for: .milliseconds(600))
        #expect(!coordinator.events.contains(.guestUnresponsive))

        machine.undrawn = nil
        try await eventually { coordinator.events.contains(.guestUnresponsive) }
        machine.refuseGuestAgentConnections(0)
        machine.finish(with: .stopped)
        await run.value
    }

    // A hold ends a silence: a guest still silent after it is reported again, and its next answer once (ADR-0110).
    @Test func recordsUnresponsiveAgainAfterAHold() async throws {
        let (_, machine, run, coordinator) = try await runningMachine()
        try await eventually { machine.guest.answered.contains("session/state") }
        machine.refuseGuestAgentConnections(.max)
        machine.guest.disconnect()
        try await eventually { coordinator.events.contains(.guestUnresponsive) }

        machine.emit(.paused(.person))
        try await eventually { coordinator.reportedStates.last == .paused }
        try await Task.sleep(for: .milliseconds(100))
        let resumed = ContinuousClock.now
        machine.emit(.resumed)
        try await eventually { coordinator.events.filter { $0 == .guestUnresponsive }.count == 2 }
        #expect(ContinuousClock.now - resumed >= .milliseconds(200), "unresponsiveAfter of a still screen")

        let connected = VirtualMachineEvent.Kind.agentConnected(agent: "0.2.0 (aaaaaaaa)")
        machine.refuseGuestAgentConnections(0)
        try await eventually { coordinator.events.filter { $0 == connected }.count == 2 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(coordinator.events.filter { $0 == connected }.count == 2)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func turnsSessionChangesIntoEvents() {
        let signedIn = GuestSessionState(isGraphical: true, user: "me", isLocked: false)

        #expect(
            VirtualMachineRunner.changes(from: nil, to: GuestSessionState(isGraphical: true, showsLoginScreen: true))
                == [.loginScreen])
        #expect(VirtualMachineRunner.changes(from: nil, to: signedIn) == [.signedIn(user: "me")])
        #expect(VirtualMachineRunner.changes(from: signedIn, to: signedIn).isEmpty)
        #expect(VirtualMachineRunner.changes(from: nil, to: GuestSessionState(isGraphical: false)).isEmpty)
    }

    // An automatic sign-in can end between two heartbeats, so no login screen comes between.
    @Test func saysTheSameAccountSignedInAgainAfterARestart() async throws {
        let (_, machine, run, coordinator) = try await runningMachine()
        try await eventually { coordinator.events.contains(.signedIn(user: "me")) }

        machine.emit(.restarted(lastScreen: nil))

        try await eventually { coordinator.events.contains(.restarted(inARow: nil)) }
        try await eventually { coordinator.events.filter { $0 == .signedIn(user: "me") }.count == 2 }
        #expect(!coordinator.events.contains(.loginScreen))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func readsTheWorkersLog() async throws {
        let (runner, machine, run, _) = try await runningMachine()

        #expect(try await runner.workerLog() == "worker log")
        machine.finish(with: .stopped)
        await run.value
    }

    // Every run sets the guest's clock once, at the agent's first answer (ADR-0065).
    @Test func setsTheClockAtTheAgentsFirstAnswer() async throws {
        let started = Date.now
        let (runner, machine, run, _) = try await runningMachine()
        try await eventually { await runner.agentStatus().guest != nil }
        #expect(machine.guest.clockSettings.count == 1)
        #expect(try #require(machine.guest.clockSettings.first).date >= started)

        machine.guest.disconnect()
        _ = try await runner.guest(.info)
        #expect(machine.guestAgentConnections >= 2)
        #expect(machine.guest.clockSettings.count == 1, "once a run")
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func setsTheClockOfARestoredMachine() async throws {
        var spec = spec
        spec.savedState = .snapshot(URL(filePath: "/tmp/snapshot", directoryHint: .isDirectory))
        spec.savedNetworkPath = .direct
        let before = Date.now
        let (_, machine, run, _) = try await runningMachine(spec)

        try await eventually { machine.guest.clockSettings.count == 1 }
        #expect(try #require(machine.guest.clockSettings.first).date >= before)
        machine.finish(with: .stopped)
        await run.value
    }

    // MARK: - Paused for disk space (ADR-0046)

    static let volumeFull = PauseReason.volumeFull(path: "/Volumes/Full/disk.img")
    static let fullVolume = volumeFull.description
    static let paused = FakeWorkerCoordinator.Report(state: .paused, detail: fullVolume, pauseReason: volumeFull)

    @Test func reportsAPauseWhileTheHostDiskIsFull() async throws {
        let (_, machine, run, coordinator) = try await runningMachine()
        try await eventually { coordinator.events.contains(.agentConnected(agent: "0.2.0 (aaaaaaaa)")) }

        machine.emit(.paused(Self.volumeFull))
        try await eventually { coordinator.reports.last == Self.paused }
        // A held guest's agent cannot answer, which is no reason to call it lost.
        machine.guest.disconnect()
        machine.refuseGuestAgentConnections(.max)
        try await Task.sleep(for: .milliseconds(300))
        #expect(!coordinator.events.contains(.agentLost))
        #expect(!coordinator.events.contains(.guestUnresponsive))

        machine.refuseGuestAgentConnections(0)
        machine.emit(.resumed)
        try await eventually { coordinator.reports.last == .init(state: .running) }
        machine.finish(with: .stopped)
        await run.value
    }

    // Neither the agent nor the power button: a paused guest answers neither (ADR-0049).
    @Test func stopsAPausedMachineAtOnce() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine()
        try await eventually { await runner.agentStatus().guest != nil }
        machine.ignoreStopRequests()
        machine.emit(.paused(Self.volumeFull))
        try await eventually { coordinator.reportedStates.last == .paused }

        let started = ContinuousClock.now
        await runner.shutDown()
        await run.value

        #expect(ContinuousClock.now - started < .seconds(5), "without the 30 seconds a guest gets to shut down")
        #expect(machine.stopRequests == 0 && machine.guest.powerOffs == 0)
        #expect(
            coordinator.reports.suffix(2) == [
                Self.turningPausedOff, .init(state: .stopped, detail: Self.turnedOffWhilePaused),
            ])
    }

    static let turnedOffWhilePaused =
        "The machine was paused, so it was turned off as by a power cut: the volume holding /Volumes/Full/disk.img is "
        + "full."

    @Test func refusesSnapshotsAndInputWhilePaused() async throws {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        let (runner, machine, run, coordinator) = try await runningMachine(spec)
        try await eventually { await runner.agentStatus().guest != nil }
        machine.guest.holdsDiskFlushes = true
        machine.emit(.paused(Self.volumeFull))
        try await eventually { coordinator.reportedStates.last == .paused }
        let paused = ServiceError.machinePaused(spec.name, Self.fullVolume, reason: Self.volumeFull)

        await #expect(throws: paused) {
            try await runner.snapshot(into: URL(filePath: "/tmp/snapshot"), includingMemory: false).isWhole
        }
        await #expect(throws: paused) { try await runner.perform([.type("a")], by: .agent) }
        await #expect(throws: paused) {
            try await runner.waitForDisplay(.stable(quiet: .milliseconds(10)), timeout: .seconds(5))
        }
        #expect(machine.snapshots.isEmpty && machine.performed.isEmpty)
        #expect(try await runner.screenshot(maxPixelSize: nil).width == 800, "its screen still shows")
        #expect(await runner.agentStatus().problem?.description == "The machine is paused: \(Self.fullVolume).")
        machine.guest.holdsDiskFlushes = false
        machine.finish(with: .stopped)
        await run.value
    }

    // Its time stood still during the pause.
    @Test func setsTheGuestClockAfterAPause() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine()
        try await eventually { await runner.agentStatus().guest != nil }
        machine.emit(.paused(Self.volumeFull))
        try await eventually { coordinator.reportedStates.last == .paused }
        #expect(machine.guest.clockSettings.count == 1, "the agent's first answer")

        let resumed = Date.now
        machine.emit(.resumed)
        try await eventually { machine.guest.clockSettings.count == 2 }
        #expect(try #require(machine.guest.clockSettings.last).date >= resumed)
        machine.finish(with: .stopped)
        await run.value
    }

    // A restarted supervisor learns of the pause from the rejoin's state, and of its reason from the report after it.
    @Test func reportsThePauseAgainAfterARejoin() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine()
        machine.emit(.paused(Self.volumeFull))
        try await eventually { coordinator.reportedStates.last == .paused }

        await runner.rejoin()

        #expect(coordinator.rejoins.map(\.state) == [.paused])
        #expect(coordinator.reports.filter { $0 == Self.paused }.count == 2)
        machine.finish(with: .stopped)
        await run.value
    }

    // A setting the agent answers only after a second pause is late, so the clock is set again.
    @Test func reportsAPauseWhileTheClockIsBeingSet() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine()
        try await eventually { await runner.agentStatus().guest != nil }
        machine.guest.holdsClockSettings = true
        machine.emit(.paused(Self.volumeFull))
        machine.emit(.resumed)
        try await eventually { coordinator.reportedStates == [.running, .paused, .running] }

        machine.emit(.paused(Self.volumeFull))
        try await eventually { coordinator.reportedStates == [.running, .paused, .running, .paused] }
        await #expect(throws: ServiceError.machinePaused(spec.name, Self.fullVolume, reason: Self.volumeFull)) {
            try await runner.perform([.type("a")], by: .agent)
        }
        machine.emit(.resumed)
        try await eventually { coordinator.reportedStates.count == 5 }
        let resumed = Date.now
        machine.guest.holdsClockSettings = false
        try await eventually { machine.guest.clockSettings.count == 3 }
        #expect(try #require(machine.guest.clockSettings.last).date >= resumed)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func setsTheClockOnAHeartbeatAfterAFailure() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine()
        try await eventually { await runner.agentStatus().guest != nil }
        try await eventually { machine.guest.clockSettings.count == 1 }
        machine.guest.refuseClockSettings(1)
        machine.emit(.paused(Self.volumeFull))
        let resumed = Date.now
        machine.emit(.resumed)
        try await eventually { coordinator.reportedStates == [.running, .paused, .running] }

        try await eventually { machine.guest.clockSettings.count == 2 }
        #expect(try #require(machine.guest.clockSettings.last).date >= resumed)
        #expect(machine.guest.isConnected, "on the same connection")
        machine.finish(with: .stopped)
        await run.value
    }

    // The guest's grace to shut down outlasts the suite's limit, so only the pause ends the stop.
    @Test func stopsAtOnceWhenTheMachinePausesWhileShuttingDown() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine { $0.isReachable = false }
        machine.ignoreStopRequests()
        let shutDown = Task { await runner.shutDown(timeout: .seconds(3600)) }
        try await eventually { machine.stopRequests == 1 }

        machine.emit(.resumed)
        machine.emit(.paused(Self.volumeFull))
        await ended(shutDown, run, machine)

        let states = coordinator.reportedStates
        let afterStop = states.drop { $0 != .stopping }
        #expect(
            !afterStop.contains(.running) && !afterStop.contains(.paused) && afterStop.last == .stopped, "\(states)")
        #expect(coordinator.reports.last == .init(state: .stopped, detail: Self.turnedOffWhilePaused))
    }

    // The agent's time and the guest's grace outlast the suite's limit, so only the pause ends the stop (ADR-0049).
    @Test func stopsAtOnceWhenTheMachinePausesWhileTheAgentIsAsked() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine(heartbeatTimeout: .seconds(3600))
        try await eventually { await runner.agentStatus().guest != nil }
        machine.guest.powerOffOutcome = .hangs
        let shutDown = Task { await runner.shutDown(timeout: .seconds(3600)) }
        try await eventually { machine.guest.powerOffs == 1 }

        machine.emit(.paused(Self.volumeFull))
        await ended(shutDown, run, machine)

        #expect(machine.stopRequests == 0)
        #expect(
            coordinator.reports.suffix(2) == [
                .init(state: .stopping, detail: "Asking the guest agent to shut the guest down."),
                .init(state: .stopped, detail: Self.turnedOffWhilePaused),
            ])
    }

    // No cancel reaches the runner's stop task, so the time limit disconnects the agent and stops the machine.
    func ended(_ shutDown: Task<Void, Never>, _ run: Task<Void, Never>, _ machine: FakeMachine) async {
        await withTaskCancellationHandler {
            await shutDown.value
            await run.value
        } onCancel: {
            machine.guest.disconnect()
            machine.finish(with: .stopped)
        }
    }

    // Before its assignment the runner knows the machine by its identifier alone.
    @Test func cannotBeControlledBeforeTheMachineRuns() async {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))

        await #expect(throws: ServiceError.workerNotReady(spec.id.description)) {
            try await makeRunner(coordinator).screenshot(maxPixelSize: nil)
        }
    }
}

// MARK: - Thumbnails and installation progress (ADR-0047)

extension VirtualMachineRunnerTests {
    @Test func servesScreenshotsAtTheAskedSize() async throws {
        var spec = spec
        spec.display = DisplaySpec(width: 2880, height: 1800)
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }

        let thumbnail = try await runner.screenshot(maxPixelSize: 960)
        let full = try await runner.screenshot(maxPixelSize: nil)

        #expect(thumbnail.width == 960 && thumbnail.height == 600)
        #expect(full.width == 2880 && full.height == 1800)
        #expect(engine.machines.first?.screenshotSizes == [960, nil])
        engine.machines.first?.finish(with: .stopped)
        await run.value
    }

    @Test func reportsMacOSInstallFractions() async throws {
        var spec = spec
        spec.boot = .macOS(
            MacOSBoot(
                hardwareModel: URL(filePath: "/fake/hardware-model.bin"),
                auxiliaryStorage: URL(filePath: "/fake/auxiliary-storage.bin"),
                restoreImage: URL(filePath: "/fake/restore.ipsw")))
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)

        await runner.run(MachineAssignment(spec: spec))

        try await eventually { coordinator.progress == [0.5, 1] }
        #expect(coordinator.reports.allSatisfy { $0.detail?.contains("%") != true }, "no fraction as text")
        #expect(
            coordinator.reports.last == FakeWorkerCoordinator.Report(state: .stopped, detail: "macOS is installed."))
    }
}
