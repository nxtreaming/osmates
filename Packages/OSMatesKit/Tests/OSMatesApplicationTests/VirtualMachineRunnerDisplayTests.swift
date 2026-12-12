import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// The worker changes a running engine machine's display: the device, then Windows, then what the display shows
// (ADR-0044).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineRunnerDisplayTests {
    let engine = FakeEngine()
    let log = Log()

    final class Log: Sendable {
        let lines = Mutex<[String]>([])
    }

    static func spec(
        system: GuestOperatingSystem = .windows, display: DisplaySpec = DisplaySpec(width: 1920, height: 1200)
    )
        -> VirtualMachineSpec
    {
        VirtualMachineSpec(
            name: "win", cpuCount: 4, memorySize: 4 << 30,
            boot: .firmware(
                FirmwareBoot(
                    code: URL(filePath: "/win/firmware.fd"), variables: URL(filePath: "/win/nvram.bin"),
                    processor: .standard)),
            disks: [DiskSpec(image: URL(filePath: "/win/disk.img"))], display: display, guestSystem: system)
    }

    // A running machine whose agent answers, and the runner.
    func running(
        _ spec: VirtualMachineSpec = spec(), guestStep: Duration = .seconds(2),
        shownWithin: Duration = .milliseconds(300), heartbeat: Duration = .milliseconds(20),
        gpuDrawsAfterLogin: Duration = .seconds(10), prepare: @escaping @Sendable (FakeGuestAgent) -> Void = { _ in },
        clock: any Clock<Duration> = SuspendingClock()
    ) async throws -> (runner: VirtualMachineRunner, coordinator: FakeWorkerCoordinator, run: Task<Void, Never>) {
        let system = spec.guestSystem ?? .linux
        engine.prepareGuest = { guest in
            guest.identity = FakeGuestAgent.identity(system: system)
            prepare(guest)
        }
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let log = log
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)],
            timing: VirtualMachineRunner.Timing(
                guestAgentWait: .seconds(5), heartbeatInterval: heartbeat, heartbeatTimeout: .milliseconds(200),
                agentLostAfter: .seconds(10), unresponsiveAfter: .seconds(20), displayGuestStep: guestStep,
                displayShownWithin: shownWithin, gpuDrawsAfterLogin: gpuDrawsAfterLogin, clock: clock),
            guestAgents: .success(FakeGuestAgent.packages), log: { line in log.lines.withLock { $0.append(line) } })
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }
        return (runner, coordinator, run)
    }

    var machine: FakeMachine {
        get throws { try #require(engine.machines.first) }
    }

    // The window asks as a live resize ends, without waiting for the outcome.
    func ask(_ runner: VirtualMachineRunner, _ width: Int, _ height: Int, scale: Int = 1) async throws {
        Task { _ = await runner.windowAsksForDisplay(DisplaySpec(width: width, height: height, scale: scale)) }
        try await Task.sleep(for: .milliseconds(20))
    }

    func shows(_ width: Int, _ height: Int, scale: Int = 1) -> VirtualMachineEvent.Kind {
        .displayChanged(DisplaySpec(width: width, height: height, scale: scale))
    }

    func stop(_ run: Task<Void, Never>) async throws {
        engine.machines.first?.finish(with: .stopped)
        try await value(of: run)
    }

    func agentConnected(_ coordinator: FakeWorkerCoordinator) async throws {
        try await eventually { coordinator.events.contains { if case .agentConnected = $0 { true } else { false } } }
    }

    // The agent answers, and the display/set of the user signed in at the start has run.
    func settled(_ coordinator: FakeWorkerCoordinator) async throws {
        try await agentConnected(coordinator)
        try await eventually { try !machine.guest.displays.isEmpty }
        try await Task.sleep(for: .milliseconds(50))
    }

    func isSettled(_ coordinator: FakeWorkerCoordinator, _ machine: FakeMachine) async -> Bool {
        coordinator.events.contains { if case .agentConnected = $0 { true } else { false } }
            && !machine.guest.displays.isEmpty
    }

    @Test func resizesThroughTheEngineAndTheAgent() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)

        let result = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))

        #expect(result.outcome == .shown)
        #expect(result.guest == GuestDisplayState(width: 1600, height: 1000, dpi: 96, scale: 1))
        #expect(try machine.resizes == [DisplaySpec(width: 1600, height: 1000)])
        #expect(try machine.guest.displays.last == DisplaySpec(width: 1600, height: 1000))
        #expect(try await runner.displayState().width == 1600)
        try await stop(run)
    }

    @Test func dropsARequestForWhatIsShown() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let display = DisplaySpec(width: 1600, height: 1000)
        _ = try await runner.resizeDisplay(display)
        let asked = try machine.guest.displays.count

        let again = try await runner.resizeDisplay(display)

        #expect(again.outcome == .shown)
        #expect(try machine.resizes == [display] && machine.guest.displays.count == asked)
        try await stop(run)
    }

    @Test func coalescesWindowRequestsLatestWins() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let machine = try machine
        machine.holdDisplayResizes()

        try await ask(runner, 1600, 1000)
        try await eventually { machine.resizes.count == 1 }
        try await ask(runner, 1680, 1050)
        try await ask(runner, 1280, 800)
        try await Task.sleep(for: .milliseconds(50))
        machine.releaseDisplayResizes()

        try await eventually { machine.guest.displays.last == DisplaySpec(width: 1280, height: 800) }
        #expect(machine.resizes == [DisplaySpec(width: 1600, height: 1000), DisplaySpec(width: 1280, height: 800)])
        #expect(try await runner.displayState().width == 1280)
        try await stop(run)
    }

    // The firmware, Setup or a driver without MSI-X: the size waits for the driver's next start.
    @Test func waitsInTheDeviceWithoutAnAcknowledgement() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let asked = try machine.guest.displays.count
        try machine.deviceResults = [.pending("the display driver has not started")]

        let result = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))

        #expect(result.outcome == .pending(reason: .noDriver(reason: "the display driver has not started")))
        #expect(try machine.guest.displays.count == asked, "Windows cannot show a mode its driver lacks")
        try await stop(run)
    }

    @Test func appliesAPendingSizeWhenTheAgentConnects() async throws {
        let (runner, _, run) = try await running(prepare: { $0.isReachable = false })

        let result = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))
        #expect(result.outcome == .pending(reason: .noAgent))
        try machine.guest.isReachable = true

        try await eventually { try machine.guest.displays.contains(DisplaySpec(width: 1600, height: 1000)) }
        try await eventually { try await runner.displayState().width == 1600 }
        try await stop(run)
    }

    // At the login screen and the elevation prompt Windows has no user's desktop to change; a locked one takes it.
    @Test func waitsForTheUsersDesktop() async throws {
        let (runner, coordinator, run) = try await running(prepare: {
            $0.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        })
        try await agentConnected(coordinator)
        let guest = try machine.guest

        let atLogin = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))
        #expect(atLogin.outcome == .pending(reason: .noDesktop))
        guest.signIn("me")
        try await eventually { guest.displays.last == DisplaySpec(width: 1600, height: 1000) }

        guest.session = GuestSessionState(isGraphical: true, user: "me", dialogs: [.elevation])
        try await eventually { coordinator.events.contains(.dialogShown(.elevation)) }
        let prompted = try await runner.resizeDisplay(DisplaySpec(width: 1280, height: 800))
        #expect(prompted.outcome == .pending(reason: .noDesktop))
        guest.session = GuestSessionState(isGraphical: true, user: "me")
        try await eventually { guest.displays.last == DisplaySpec(width: 1280, height: 800) }

        guest.session = GuestSessionState(isGraphical: true, user: "me", isLocked: true)
        try await eventually { coordinator.events.contains(.locked) }
        let locked = try await runner.resizeDisplay(DisplaySpec(width: 1920, height: 1200))
        #expect(locked.outcome == .shown)
        try await stop(run)
    }

    @Test func reportsAFailedAcknowledgement() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let reason = "the driver cleared the display event without reading the new size"
        try machine.deviceResults = [.failed(reason)]

        let result = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))

        #expect(result.outcome == .failed(reason: reason) && result.verification.status == .failed)
        try await stop(run)
    }

    @Test func checksPointsAgainstTheShownSize() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let corner = InputAction.move(to: DisplayPoint(x: 1500, y: 900))
        _ = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))
        try await runner.perform([corner], by: .agent)

        _ = try await runner.resizeDisplay(DisplaySpec(width: 1280, height: 800))

        await #expect(throws: ServiceError.self) { try await runner.perform([corner], by: .agent) }
        #expect(try machine.performed == [corner, .move(to: DisplayPoint(x: 1279, y: 799))])
        try await stop(run)
    }

    // Windows moves its pointer when its mode changes; it is back where it was when the change answers.
    @Test func placesThePointerAgainAfterAResize() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        _ = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))
        try await runner.perform([.move(to: DisplayPoint(x: 1500, y: 900))], by: .agent)

        _ = try await runner.resizeDisplay(DisplaySpec(width: 1280, height: 800))

        #expect(try machine.performed.last == .move(to: DisplayPoint(x: 1279, y: 799)))
        #expect(try await runner.displayState().pointer == DisplayPoint(x: 1279, y: 799))
        let click = InputAction.click(at: DisplayPoint(x: 10, y: 10), button: .left, count: 1, modifiers: [])
        try await runner.perform([click], by: .agent)
        #expect(try machine.performed.suffix(2) == [.move(to: DisplayPoint(x: 1279, y: 799)), click])
        try await stop(run)
    }

    // A move while a change the window asked for works.
    @Test func placesThePointerWhereAnInputDuringAChangePutIt() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let machine = try machine
        machine.holdDisplayResizes()
        try await ask(runner, 1680, 1050)
        try await eventually { machine.resizes.count == 1 }

        try await runner.perform([.move(to: DisplayPoint(x: 1800, y: 1100))], by: .agent)
        machine.releaseDisplayResizes()
        let result = try await runner.resizeDisplay(DisplaySpec(width: 1280, height: 800))

        #expect(result.outcome == .shown)
        #expect(machine.performed.last == .move(to: DisplayPoint(x: 1279, y: 799)))
        #expect(try await runner.displayState().pointer == DisplayPoint(x: 1279, y: 799))
        try await stop(run)
    }

    // The first input to place the pointer has not finished when a change shows.
    @Test func placesThePointerWhereAnInputStillRunningPutIt() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let machine = try machine
        machine.holdInput()
        let move = InputAction.move(to: DisplayPoint(x: 1800, y: 1100))
        let input = Task { try await runner.perform([move], by: .agent) }
        try await eventually { machine.performed.last == move }

        let result = try await runner.resizeDisplay(DisplaySpec(width: 1280, height: 800))
        machine.releaseInput()
        try await input.value

        #expect(result.outcome == .shown)
        #expect(try await runner.displayState().pointer == DisplayPoint(x: 1279, y: 799))
        let click = InputAction.click(at: DisplayPoint(x: 10, y: 10), button: .left, count: 1, modifiers: [])
        try await runner.perform([click], by: .agent)
        #expect(machine.performed.suffix(2) == [.move(to: DisplayPoint(x: 1279, y: 799)), click])
        try await stop(run)
    }

    // A paste that holds the input turn until `release` finishes.
    func pasteHoldingTheInputTurn(of runner: VirtualMachineRunner) async
        -> (paste: Task<Void, Never>, release: AsyncStream<Void>.Continuation)
    {
        let (taken, take) = AsyncStream.makeStream(of: Void.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        let paste = Task {
            await runner.withInputTurn {
                take.finish()
                for await _ in released {}
            }
        }
        for await _ in taken {}
        return (paste, release)
    }

    // A paste holds the input turn while its files go to the guest; changes do not wait for it.
    @Test func resizesWhileAPasteHoldsTheInputTurn() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        _ = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))
        let before = InputAction.move(to: DisplayPoint(x: 1500, y: 900))
        try await runner.perform([before], by: .agent)
        let (paste, release) = await pasteHoldingTheInputTurn(of: runner)

        let smaller = try await runner.resizeDisplay(DisplaySpec(width: 1280, height: 800))
        let wider = try await runner.resizeDisplay(DisplaySpec(width: 1440, height: 900))

        #expect(smaller.outcome == .shown && wider.outcome == .shown)
        #expect(try machine.performed.last == before)
        #expect(try await runner.displayState().pointer == DisplayPoint(x: 1439, y: 899))
        release.finish()
        await paste.value
        try await eventually { try machine.performed.last == .move(to: DisplayPoint(x: 1439, y: 899)) }
        try await stop(run)
    }

    @Test func placesThePointerBeforeAnInputThatWaitedForAPaste() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        _ = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))
        try await runner.perform([.move(to: DisplayPoint(x: 1500, y: 900))], by: .agent)
        let (paste, release) = await pasteHoldingTheInputTurn(of: runner)
        _ = try await runner.resizeDisplay(DisplaySpec(width: 1280, height: 800))
        let click = InputAction.click(at: DisplayPoint(x: 10, y: 10), button: .left, count: 1, modifiers: [])

        let input = Task { try await runner.perform([click], by: .agent) }
        release.finish()
        await paste.value
        try await input.value

        #expect(try machine.performed.suffix(2) == [.move(to: DisplayPoint(x: 1279, y: 799)), click])
        #expect(try await runner.displayState().pointer == DisplayPoint(x: 10, y: 10))
        try await stop(run)
    }

    // The person's pointer on the window goes as any caller's input, so a resize puts it back where the window left it
    // (ADR-0043).
    @Test func placesThePointerWhereTheWindowsInputPutIt() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let machine = try machine
        let drag: [InputAction] = [
            .buttonDown(.left, at: DisplayPoint(x: 1700, y: 1000)), .move(to: DisplayPoint(x: 1800, y: 1100)),
            .buttonUp(.left, at: DisplayPoint(x: 1800, y: 1100)),
        ]
        for action in drag {
            machine.windowInput(action)
        }
        try await eventually { machine.performed == drag }

        let result = try await runner.resizeDisplay(DisplaySpec(width: 1280, height: 800))

        #expect(result.outcome == .shown)
        #expect(machine.performed.last == .move(to: DisplayPoint(x: 1279, y: 799)))
        #expect(try await runner.displayState().pointer == DisplayPoint(x: 1279, y: 799))
        try await stop(run)
    }

    @Test func sendsTheWindowsInputAfterAPasteAndThePointersPlace() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let machine = try machine
        let move = InputAction.move(to: DisplayPoint(x: 1800, y: 1100))
        machine.windowInput(move)
        try await eventually { machine.performed == [move] }
        let (paste, release) = await pasteHoldingTheInputTurn(of: runner)
        _ = try await runner.resizeDisplay(DisplaySpec(width: 1280, height: 800))
        let click: [InputAction] = [
            .buttonDown(.left, at: DisplayPoint(x: 10, y: 10)), .buttonUp(.left, at: DisplayPoint(x: 10, y: 10)),
        ]

        for action in click {
            machine.windowInput(action)
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(machine.performed == [move], "the paste holds the input turn")
        release.finish()
        await paste.value

        try await eventually { machine.performed.count == 4 }
        #expect(machine.performed == [move, .move(to: DisplayPoint(x: 1279, y: 799))] + click)
        #expect(try await runner.displayState().pointer == DisplayPoint(x: 10, y: 10))
        try await stop(run)
    }

    // A drop can hold the input turn for seconds: what the person did meanwhile goes as the last move, and the scrolls
    // as one, so that the guest neither replays the way the pointer went nor loses a click.
    @Test func mergesTheWindowsMovesAndScrollsThatWait() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let machine = try machine
        let (paste, release) = await pasteHoldingTheInputTurn(of: runner)
        let point = DisplayPoint(x: 10, y: 10)
        let click: [InputAction] = [.buttonDown(.left, at: point), .buttonUp(.left, at: point)]

        for step in 0..<2000 {
            machine.windowInput(.move(to: DisplayPoint(x: step % 1920, y: step % 1200)))
        }
        for action in click {
            machine.windowInput(action)
        }
        for _ in 0..<3 {
            machine.windowInput(.scroll(at: point, deltaX: 0, deltaY: -1, modifiers: []))
        }
        let waiting: [InputAction] =
            [.move(to: DisplayPoint(x: 79, y: 799))] + click
            + [.scroll(at: point, deltaX: 0, deltaY: -3, modifiers: [])]
        try await eventually { await runner.windowInputs == waiting.map(WindowInput.action) }
        release.finish()
        await paste.value

        try await eventually { machine.performed == waiting }
        try await stop(run)
    }

    // The view has let the button go, so the guest's goes up too, at the edge of a display that shrank meanwhile.
    @Test func letsTheWindowsButtonGoAtTheEdgeOfADisplayThatShrank() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let machine = try machine
        let down = InputAction.buttonDown(.left, at: DisplayPoint(x: 1700, y: 1000))
        machine.windowInput(down)
        try await eventually { machine.performed == [down] }
        _ = try await runner.resizeDisplay(DisplaySpec(width: 1280, height: 800))

        machine.windowInput(.buttonUp(.left, at: DisplayPoint(x: 1700, y: 1000)))

        let edge = DisplayPoint(x: 1279, y: 799)
        try await eventually { machine.performed.count == 3 }
        #expect(machine.performed == [down, .move(to: edge), .buttonUp(.left, at: edge)])
        try await stop(run)
    }

    @Test func reportsAScaleThatWaitsForASignIn() async throws {
        let (runner, coordinator, run) = try await running(Self.spec(display: DisplaySpec(width: 2880, height: 1800)))
        try await settled(coordinator)

        let result = try await runner.resizeDisplay(DisplaySpec(width: 2880, height: 1800, scale: 2))

        #expect(result.outcome == .shown && result.guest?.isScaleInEffect == false)
        #expect(result.description.contains("200% applies when the user signs in next"))
        #expect(await runner.agentStatus().display?.isScaleInEffect == false)
        let guest = try machine.guest
        guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        try await eventually { coordinator.events.contains(.loginScreen) }
        guest.signIn("me")
        try await eventually { await runner.agentStatus().display?.dpi == 192 }
        try await stop(run)
    }

    @Test func resendsDisplaySetWhenAUserSignsIn() async throws {
        let (_, coordinator, run) = try await running()
        let guest = try machine.guest
        try await eventually { guest.displays == [DisplaySpec(width: 1920, height: 1200)] }

        guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        try await eventually { coordinator.events.contains(.loginScreen) }
        guest.signIn("ann")

        try await eventually { guest.displays.count == 2 }
        #expect(guest.displays.last == DisplaySpec(width: 1920, height: 1200))
        try await stop(run)
    }

    // Windows' welcome screen refuses the mode for a moment after a sign-in: display/set tries again soon, not at the
    // session's next poll, and the log says what the agent answered. The runner's clock moves only until the session's
    // poll sees the sign-in, so the tries after it never outlast the sign-in's 5 seconds, however slowly they run.
    @Test func retriesDisplaySetSoonAfterASignIn() async throws {
        let clock = ManualClock()
        let (_, coordinator, run) = try await running(
            heartbeat: .seconds(3),
            prepare: {
                $0.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
            }, clock: clock)
        try await drive(clock) { coordinator.events.contains { if case .agentConnected = $0 { true } else { false } } }
        let guest = try machine.guest
        guest.desktopRefusals = 2

        guest.signIn("me")
        try await drive(clock) { coordinator.events.contains(.signedIn(user: "me")) }
        try await eventually { !guest.displays.isEmpty }

        #expect(guest.displays == [DisplaySpec(width: 1920, height: 1200)])
        // The change logs once the display shows the size, a moment after display/set.
        let logged = { log.lines.withLock { $0 }.last { $0.contains("display/set in") } }
        try await eventually { logged() != nil }
        let line = try #require(logged())
        // Tries the polls asked for would log one try each: three on one line are the step's own.
        #expect(line.contains("3 tries (refused: \(FakeGuestAgent.secureDesktop))"))
        try await stop(run)
    }

    // Windows' Settings can choose a size the machine does not take, as 800 x 600 below the Windows floor.
    @Test func recordsDisplayChangedOnlyForSizesThatPassTheRule() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let machine = try machine

        machine.emit(.displayChanged(DisplaySpec(width: 800, height: 600)))
        machine.emit(.displayChanged(DisplaySpec(width: 1680, height: 1050)))

        try await eventually { coordinator.events.contains(shows(1680, 1050)) }
        #expect(!coordinator.events.contains(shows(800, 600)))
        // The next resize to that size is one the machine already has.
        machine.guest.shownDisplay = (1680, 1050)
        _ = try await runner.resizeDisplay(DisplaySpec(width: 1680, height: 1050))
        #expect(machine.resizes.isEmpty)
        #expect(log.lines.withLock { $0 }.contains { $0.contains("does not take") })
        try await stop(run)
    }

    // Windows shows sizes of its own while a session starts, as the monitor's first mode at the welcome screen.
    @Test func keepsASizeThatWaitsOverOneWindowsShowsItself() async throws {
        let (runner, coordinator, run) = try await running(prepare: {
            $0.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        })
        try await agentConnected(coordinator)
        let machine = try machine

        let atLogin = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))
        #expect(atLogin.outcome == .pending(reason: .noDesktop))
        machine.guest.desktopRefusals = 1000
        machine.guest.signIn("me")
        try await eventually { coordinator.events.contains(.signedIn(user: "me")) }
        machine.emit(.displayChanged(DisplaySpec(width: 1280, height: 800)))
        try await eventually { log.lines.withLock { $0 }.contains { $0.contains("changes to 1600 x 1000") } }
        machine.guest.desktopRefusals = 0

        try await eventually { machine.guest.displays.last == DisplaySpec(width: 1600, height: 1000) }
        #expect(!coordinator.events.contains(shows(1280, 800)))
        try await stop(run)
    }

    // After a boot or a restart Windows' login screen shows a size its display database keeps, also once the agent
    // answers; the next sign-in sets the machine's.
    @Test func keepsTheDisplayOverOneShownWithNobodySignedIn() async throws {
        let (_, coordinator, run) = try await running(prepare: {
            $0.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        })
        try await agentConnected(coordinator)
        let machine = try machine

        machine.emit(.displayChanged(DisplaySpec(width: 1440, height: 900)))
        try await eventually { log.lines.withLock { $0 }.contains { $0.contains("while nobody is signed in") } }
        machine.guest.signIn("me")

        try await eventually { machine.guest.displays.last == DisplaySpec(width: 1920, height: 1200) }
        #expect(!coordinator.events.contains(shows(1440, 900)))
        try await stop(run)
    }

    @Test func ignoresSizesTheGuestShowsBeforeItsAgentAnswers() async throws {
        let (_, coordinator, run) = try await running(prepare: { $0.isReachable = false })

        try machine.emit(.displayChanged(DisplaySpec(width: 1024, height: 768)))
        try await Task.sleep(for: .milliseconds(100))

        #expect(!coordinator.events.contains(shows(1024, 768)))
        try await stop(run)
    }

    // ADR-0064: the size and scale the saved state shows are the machine's before its agent answers, and only those.
    @Test func takesTheDisplayOfTheRestoredState() async throws {
        var spec = Self.spec()
        spec.savedState = .snapshot(URL(filePath: "/win/snapshot", directoryHint: .isDirectory))
        spec.savedNetworkPath = .direct
        engine.restoredDisplay = DisplaySpec(width: 2880, height: 1800, scale: 2)
        let (_, coordinator, run) = try await running(spec, prepare: { $0.isReachable = false })

        try await eventually { coordinator.events.contains(shows(2880, 1800, scale: 2)) }
        try machine.emit(.displayChanged(DisplaySpec(width: 1024, height: 768, scale: 2)))
        try await Task.sleep(for: .milliseconds(100))

        #expect(!coordinator.events.contains(shows(1024, 768, scale: 2)))
        try await stop(run)
    }

    // A Linux guest has no display/set: its own system follows the display event or not.
    @Test func treatsMinus32007AsNoGuestStep() async throws {
        let (runner, coordinator, run) = try await running(
            Self.spec(system: .linux), prepare: { $0.hasDisplaySet = false })
        try await agentConnected(coordinator)

        let result = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))

        guard case .failed(let reason) = result.outcome else {
            Issue.record("expected the guest to keep its mode")
            return
        }
        #expect(reason.contains("chooses the mode itself"))
        #expect(try machine.resizes == [DisplaySpec(width: 1600, height: 1000)] && machine.guest.displays.isEmpty)
        try await stop(run)
    }

    @Test func logsEachStepsTime() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)

        _ = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))

        let line = try #require(log.lines.withLock { $0 }.last { $0.hasPrefix("Display 1600 x 1000 at scale 1") })
        #expect(line.contains("the device had its driver's acknowledgement in"))
        #expect(line.contains("display/set in") && line.contains("shown in") && line.contains(" ms"))
        try await stop(run)
    }

    @Test func refusesASizeOutsideTheRule() async throws {
        let (runner, _, run) = try await running()

        await #expect(throws: ServiceError.self) {
            try await runner.resizeDisplay(DisplaySpec(width: 1601, height: 1000))
        }
        await #expect(throws: ServiceError.self) {
            try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000, scale: 2))
        }
        #expect(try machine.resizes.isEmpty)
        try await stop(run)
    }

    // A change that lowers the scale shows its size before it returns; that size is of the new scale.
    @Test func recordsTheSizeALowerScaleShows() async throws {
        let (runner, coordinator, run) = try await running(
            Self.spec(display: DisplaySpec(width: 2880, height: 1800, scale: 2)))
        try await settled(coordinator)
        let machine = try machine
        machine.holdDisplayResizes()

        let resize = Task { try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000)) }
        try await eventually { machine.resizes.count == 1 }
        machine.emit(.displayChanged(DisplaySpec(width: 1600, height: 1000)))
        try await eventually { coordinator.events.contains(shows(1600, 1000)) }
        machine.releaseDisplayResizes()

        #expect(try await resize.value.outcome == .shown)
        #expect(!log.lines.withLock { $0 }.contains { $0.contains("does not take") })
        try await stop(run)
    }

    // A scale that waits for the desktop comes with its size, so a restarted osmatesd takes the worker back.
    @Test func keepsAValidDisplayWhileAChangeWaits() async throws {
        let (runner, coordinator, run) = try await running(prepare: {
            $0.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        })
        try await agentConnected(coordinator)
        let display = DisplaySpec(width: 2880, height: 1800, scale: 2)

        let result = try await runner.resizeDisplay(display)
        await runner.rejoin()

        #expect(result.outcome == .pending(reason: .noDesktop))
        #expect(coordinator.rejoins.last?.display == display)
        try machine.emit(.displayChanged(DisplaySpec(width: 2880, height: 1800)))
        try await eventually { coordinator.events.contains(shows(2880, 1800, scale: 2)) }
        try await stop(run)
    }

    @Test func aLaterRequestReplacesOneThatWaits() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let machine = try machine
        machine.holdDisplayResizes()

        let first = Task { try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000)) }
        try await eventually { machine.resizes.count == 1 }
        let replaced = Task { try await runner.resizeDisplay(DisplaySpec(width: 1680, height: 1050)) }
        try await Task.sleep(for: .milliseconds(50))
        let latest = Task { try await runner.resizeDisplay(DisplaySpec(width: 1280, height: 800)) }
        try await Task.sleep(for: .milliseconds(50))
        machine.releaseDisplayResizes()

        #expect(try await first.value.outcome == .shown)
        guard case .failed(let reason) = try await replaced.value.outcome else {
            Issue.record("the waiting request was not replaced")
            return
        }
        #expect(reason.contains("1280 x 800 replaced it"))
        #expect(try await latest.value.outcome == .shown)
        #expect(machine.resizes == [DisplaySpec(width: 1600, height: 1000), DisplaySpec(width: 1280, height: 800)])
        try await stop(run)
    }

    // A size that waited for the agent does not take the place of a request that came after it.
    @Test func keepsANewerRequestWhenTheAgentConnects() async throws {
        let (runner, coordinator, run) = try await running(prepare: { $0.isReachable = false })
        let waited = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))
        #expect(waited.outcome == .pending(reason: .noAgent))
        let machine = try machine
        machine.holdDisplayResizes()

        let current = Task { try await runner.resizeDisplay(DisplaySpec(width: 1680, height: 1050)) }
        try await eventually { machine.resizes.count == 2 }
        let newer = Task { try await runner.resizeDisplay(DisplaySpec(width: 1280, height: 800)) }
        try await Task.sleep(for: .milliseconds(50))
        machine.guest.isReachable = true
        try await agentConnected(coordinator)
        machine.releaseDisplayResizes()

        #expect(try await newer.value.outcome == .shown)
        _ = try await current.value
        #expect(machine.resizes.last == DisplaySpec(width: 1280, height: 800))
        #expect(!machine.resizes.dropLast().contains(DisplaySpec(width: 1280, height: 800)))
        try await stop(run)
    }

    // An agent that is there and does not answer in time is not one to wait for.
    @Test func failsADisplaySetThatTimesOut() async throws {
        let (runner, coordinator, run) = try await running(guestStep: .milliseconds(200))
        try await settled(coordinator)
        try machine.guest.displaySetHangs = true

        let result = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))

        guard case .failed(let reason) = result.outcome else {
            Issue.record("expected a failure, not \(result.outcome)")
            return
        }
        // The result names the step; the agent's answer goes to the worker's log only (ADR-0102).
        #expect(reason == "Windows' display/set failed; the worker log has the guest agent's answer")
        #expect(!result.verification.evidence.contains("did not answer"))
        #expect(log.lines.withLock { $0 }.contains { $0.hasPrefix("Windows' display/set failed: ") })
        try await stop(run)
    }

    // A failed change leaves the machine's scale, which the window's next request takes.
    @Test func failsWhenTheDisplayKeepsItsSize() async throws {
        let (runner, coordinator, run) = try await running(
            Self.spec(display: DisplaySpec(width: 2880, height: 1800, scale: 2)))
        try await settled(coordinator)
        let machine = try machine
        machine.guest.displayKeepsItsSize = true

        let result = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))

        guard case .failed(let reason) = result.outcome else {
            Issue.record("expected a failure, not \(result.outcome)")
            return
        }
        #expect(reason.contains("the display still shows 2880 x 1800"))
        try await ask(runner, 2560, 1600, scale: 2)
        try await eventually { machine.resizes.count == 2 }
        #expect(machine.resizes.last == DisplaySpec(width: 2560, height: 1600, scale: 2))
        try await stop(run)
    }

    // A sign-in that changes nothing leaves the pointer where it is.
    @Test func leavesThePointerWhenTheSizeStays() async throws {
        let (_, coordinator, run) = try await running()
        try await settled(coordinator)
        let machine = try machine
        try await machine.perform([.move(to: DisplayPoint(x: 100, y: 100))])

        machine.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        try await eventually { coordinator.events.contains(.loginScreen) }
        machine.guest.signIn("ann")
        try await eventually { machine.guest.displays.count == 2 }
        try await Task.sleep(for: .milliseconds(100))

        #expect(machine.performed == [.move(to: DisplayPoint(x: 100, y: 100))])
        try await stop(run)
    }

    // A guest whose agent has no display/set, as a Linux console's, chooses its own mode at a sign-in too.
    @Test func leavesVirtualizationDisplaysAloneAtASignIn() async throws {
        var spec = Self.spec(system: .linux)
        spec.boot = .uefi(UEFIBoot(variableStore: URL(filePath: "/dev/nvram.bin")))
        let (runner, coordinator, run) = try await running(spec, prepare: { $0.hasDisplaySet = false })
        try await agentConnected(coordinator)
        let machine = try machine
        try await machine.perform([.move(to: DisplayPoint(x: 100, y: 100))])

        machine.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        try await eventually { coordinator.events.contains(.loginScreen) }
        machine.guest.signIn("me")
        try await Task.sleep(for: .milliseconds(100))

        #expect(machine.guest.displays.isEmpty)
        #expect(machine.performed == [.move(to: DisplayPoint(x: 100, y: 100))])
        #expect(machine.resizes.isEmpty)
        _ = runner
        try await stop(run)
    }

    static func virtualization(_ system: GuestOperatingSystem, _ display: DisplaySpec) -> VirtualMachineSpec {
        var spec = Self.spec(system: system, display: display)
        spec.boot = .uefi(UEFIBoot(variableStore: URL(filePath: "/dev/nvram.bin")))
        return spec
    }

    // The framework hands the guest the size, and the end of its reconfiguration says what shows (ADR-0048); a Linux
    // console's agent answers display/set with -32007 (ADR-0136).
    @Test func resizesAVirtualizationDisplay() async throws {
        let (runner, coordinator, run) = try await running(
            Self.virtualization(.linux, DisplaySpec(width: 1280, height: 800)), prepare: { $0.hasDisplaySet = false })
        try await agentConnected(coordinator)

        let result = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))

        #expect(result.outcome == .shown)
        #expect(try machine.resizes == [DisplaySpec(width: 1600, height: 1000)])
        #expect(try machine.guest.displays.isEmpty, "no display/set for a Linux console")
        #expect(try await runner.displayState().width == 1600)
        try await eventually { coordinator.events.contains(shows(1600, 1000)) }
        try await stop(run)
    }

    // A guest that takes no new size keeps the one it shows, which the request then fails on.
    @Test func aVirtualizationRequestWithoutAnEndFails() async throws {
        let (runner, coordinator, run) = try await running(
            Self.virtualization(.linux, DisplaySpec(width: 1280, height: 800)), prepare: { $0.hasDisplaySet = false })
        try await agentConnected(coordinator)
        try machine.endsReconfigurations = false

        let result = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))

        guard case .failed(let reason) = result.outcome else {
            Issue.record("expected a failure, not \(result.outcome)")
            return
        }
        #expect(reason.contains("keeps its 1280 x 800 mode"))
        #expect(try await runner.displayState().width == 1280)
        #expect(!coordinator.events.contains(shows(1600, 1000)))
        try await stop(run)
    }

    // A Mac display asks at its screen's scale; the window's request gets no density, which the screen gives.
    @Test func asksAMacDisplayAtTheWindowsScale() async throws {
        var spec = Self.spec(system: .macOS, display: DisplaySpec(width: 1920, height: 1200))
        spec.boot = .macOS(
            MacOSBoot(hardwareModel: URL(filePath: "/m/hw"), auxiliaryStorage: URL(filePath: "/m/aux")))
        let (runner, coordinator, run) = try await running(spec)
        try await agentConnected(coordinator)

        let result = await runner.windowAsksForDisplay(DisplaySpec(width: 2880, height: 1800, scale: 2))

        #expect(result?.outcome == .shown)
        #expect(try machine.resizes == [DisplaySpec(width: 2880, height: 1800, scale: 2)])
        try await eventually { coordinator.events.contains(shows(2880, 1800, scale: 2)) }
        try await stop(run)
    }

    // MARK: - Paused for disk space (ADR-0046)

    static let volumeFull = PauseReason.volumeFull(path: "/win/disk.img")
    static let fullVolume = volumeFull.description

    func pause(_ coordinator: FakeWorkerCoordinator) async throws {
        try machine.emit(.paused(Self.volumeFull))
        try await eventually { coordinator.reportedStates.last == .paused }
    }

    // Neither the driver nor the agent of a held guest answers.
    @Test func refusesAResizeWhilePaused() async throws {
        let spec = Self.spec()
        let (runner, coordinator, run) = try await running(spec)
        try await settled(coordinator)
        try await pause(coordinator)

        await #expect(throws: ServiceError.machinePaused(spec.name, Self.fullVolume, reason: Self.volumeFull)) {
            try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))
        }
        #expect(try machine.resizes.isEmpty)
        try await stop(run)
    }

    // The window's last size waits for the guest, and no error shows.
    @Test func asksForTheWindowsSizeOnceResumed() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let machine = try machine
        try await pause(coordinator)

        try await ask(runner, 1680, 1050)
        try await ask(runner, 1600, 1000)
        try await Task.sleep(for: .milliseconds(100))
        #expect(machine.resizes.isEmpty)
        machine.emit(.resumed)

        try await eventually { machine.guest.displays.last == DisplaySpec(width: 1600, height: 1000) }
        #expect(machine.resizes == [DisplaySpec(width: 1600, height: 1000)])
        try await stop(run)
    }

    // A snapshot holds the guest as a pause does, for as long as its copies take (ADR-0053).
    @Test func asksForTheWindowsSizeOnceASnapshotEnds() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let machine = try machine
        machine.holdSnapshots()
        let snapshot = Task {
            try await runner.snapshot(into: URL(filePath: "/tmp/snapshot"), includingMemory: false).isWhole
        }
        try await eventually { machine.snapshots.count == 1 }

        try await ask(runner, 1600, 1000)
        try await Task.sleep(for: .milliseconds(100))
        #expect(machine.resizes.isEmpty)
        machine.releaseSnapshots()
        _ = try await snapshot.value

        try await eventually { machine.guest.displays.last == DisplaySpec(width: 1600, height: 1000) }
        #expect(machine.resizes == [DisplaySpec(width: 1600, height: 1000)])
        try await stop(run)
    }

    // Whether a user is at the screen is asked once the guest runs again.
    @Test func takesTheSizeShownDuringAPauseOnceResumed() async throws {
        let (_, coordinator, run) = try await running()
        try await settled(coordinator)
        let machine = try machine
        try await pause(coordinator)

        machine.emit(.displayChanged(DisplaySpec(width: 1680, height: 1050)))
        try await Task.sleep(for: .milliseconds(100))
        #expect(!coordinator.events.contains(shows(1680, 1050)))
        machine.emit(.resumed)

        try await eventually { coordinator.events.contains(shows(1680, 1050)) }
        try await stop(run)
    }

    // A display/set the pause cut waits as for the agent, and runs again once the guest does.
    @Test func setsTheDisplayAgainAfterAPauseCutItsGuestStep() async throws {
        let (runner, coordinator, run) = try await running(guestStep: .milliseconds(300))
        try await settled(coordinator)
        let machine = try machine
        machine.guest.displaySetHangs = true

        let resize = Task { try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000)) }
        try await eventually { machine.resizes.count == 1 }
        try await pause(coordinator)
        let result = try await resize.value

        #expect(result.outcome == .pending(reason: .noAgent))
        machine.guest.displaySetHangs = false
        machine.emit(.resumed)
        try await eventually { machine.guest.displays.last == DisplaySpec(width: 1600, height: 1000) }
        try await stop(run)
    }

    // The driver of a held guest reads nothing: the change waits for the guest, not for a driver's start.
    @Test func waitsForTheGuestWhenAPauseCutsTheDeviceStep() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let machine = try machine
        machine.holdDisplayResizes()
        let resize = Task { try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000)) }
        try await eventually { machine.resizes.count == 1 }
        machine.deviceResults = [.pending("no display driver read it within a second")]

        try await pause(coordinator)
        machine.releaseDisplayResizes()

        #expect(try await resize.value.outcome == .pending(reason: .noAgent))
        machine.emit(.resumed)
        try await eventually { machine.guest.displays.last == DisplaySpec(width: 1600, height: 1000) }
        #expect(machine.resizes.count == 2)
        try await stop(run)
    }

    // Windows set the mode, and the guest was held before the display showed it: the pause ends the wait for the size.
    @Test func waitsForTheGuestWhenAPauseComesBeforeTheSizeShows() async throws {
        let shownWithin = Duration.seconds(30)
        let (runner, coordinator, run) = try await running(shownWithin: shownWithin)
        try await settled(coordinator)
        let machine = try machine
        machine.guest.displayKeepsItsSize = true
        let asked = machine.guest.displays.count
        let started = ContinuousClock.now
        let resize = Task { try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000)) }
        try await eventually { machine.guest.displays.count == asked + 1 }

        try await pause(coordinator)

        #expect(try await resize.value.outcome == .pending(reason: .noAgent))
        #expect(ContinuousClock.now - started < shownWithin, "the pause, not the time, ended the wait")
        machine.guest.displayKeepsItsSize = false
        machine.emit(.resumed)
        try await eventually { try await runner.displayState().width == 1600 }
        #expect(machine.guest.displays.count == asked + 2, "display/set runs again")
        try await stop(run)
    }

    // A hold that ends before the wait for the size reads the display again, as a running machine's snapshot: the wait
    // goes on and sees the size.
    @Test func showsTheSizeWhenAPauseEndsWithinOneReadOfTheDisplay() async throws {
        let (runner, coordinator, run) = try await running(shownWithin: .seconds(30))
        try await settled(coordinator)
        let machine = try machine
        machine.guest.displayKeepsItsSize = true
        let asked = machine.guest.displays.count
        let resize = Task { try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000)) }
        try await eventually { machine.guest.displays.count == asked + 1 }

        machine.holdDisplayStates()
        try await pause(coordinator)
        machine.emit(.resumed)
        try await eventually { coordinator.reportedStates.last == .running }
        machine.releaseDisplayStates()
        machine.guest.shownDisplay = (1600, 1000)

        #expect(try await resize.value.outcome == .shown)
        #expect(machine.guest.displays.count == asked + 1)
        try await stop(run)
    }

    // A change that waited behind another leaves the device alone until the guest runs.
    @Test func leavesTheDeviceAloneForAChangeQueuedThroughAPause() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let machine = try machine
        machine.holdDisplayResizes()
        try await ask(runner, 1600, 1000)
        try await eventually { machine.resizes.count == 1 }
        try await ask(runner, 1280, 800)
        try await Task.sleep(for: .milliseconds(50))

        try await pause(coordinator)
        machine.releaseDisplayResizes()
        try await Task.sleep(for: .milliseconds(100))

        #expect(machine.resizes == [DisplaySpec(width: 1600, height: 1000)])
        machine.emit(.resumed)
        try await eventually { machine.guest.displays.last == DisplaySpec(width: 1280, height: 800) }
        #expect(machine.resizes.last == DisplaySpec(width: 1280, height: 800))
        try await stop(run)
    }

    // The display goes on before osmatesd hears that the machine runs, so a resize then is not told to wait.
    @Test func resizesOnceResumedBeforeOsmatesdHears() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let machine = try machine
        try await pause(coordinator)
        coordinator.holdsReports = true

        machine.emit(.resumed)
        try await eventually { coordinator.reportedStates.last == .running }
        let result = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))

        #expect(result.outcome == .shown)
        coordinator.holdsReports = false
        try await stop(run)
    }
}
