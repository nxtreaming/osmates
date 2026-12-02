import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The window shows the agent's pointer before each pointer action, and the person's touch stops the agent's input in
// flight, lets go of what it held and tells osmatesd before the call fails (ADR-0085).
extension VirtualMachineRunnerTests {
    struct Watched {
        var runner: VirtualMachineRunner
        var machine: FakeMachine
        var run: Task<Void, Never>
        var coordinator: FakeWorkerCoordinator
        var presenter: FakeAgentPointerPresenter
        var order: EventOrder

        func end() async {
            machine.finish(with: .stopped)
            await run.value
        }
    }

    func watchedMachine(
        limit: Duration = InputAction.approachLimit, budget: Duration = InputAction.approachBudget,
        window: Duration = InputAction.maximumTypingDuration
    ) async throws -> Watched {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        let (runner, machine, run, coordinator) = try await runningMachine(
            spec, agentPointerLimit: limit, approachBudget: budget, approachWindow: window)
        _ = try await runner.beginControl(ControlState(Self.lease))
        let order = EventOrder()
        let presenter = FakeAgentPointerPresenter(order: order)
        await runner.show(agentPointer: presenter)
        machine.record(into: order)
        coordinator.record(into: order)
        return Watched(
            runner: runner, machine: machine, run: run, coordinator: coordinator, presenter: presenter, order: order)
    }

    static let click = InputAction.click(at: DisplayPoint(x: 600, y: 500), button: .left, count: 1, modifiers: [])

    @Test func anAgentsClickWaitsForThePointer() async throws {
        let watched = try await watchedMachine()
        watched.presenter.holdApproaches()

        let call = Task { try await watched.runner.perform([Self.click], by: .agent, origin: .agent) }
        try await eventually { watched.presenter.approached.count == 1 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(watched.machine.performed.isEmpty)

        watched.presenter.releaseApproaches()
        try await call.value
        #expect(watched.machine.performed == [Self.click])
        #expect(watched.presenter.approached.first?.point == DisplayPoint(x: 600, y: 500))
        #expect(watched.presenter.approached.first?.kind == .press(.left, count: 1))
        #expect(watched.presenter.approached.first?.width == 800 && watched.presenter.approached.first?.height == 600)
        await watched.end()
    }

    @Test func eachPointerActionOfABatchWaitsInTurn() async throws {
        let watched = try await watchedMachine()
        let move = InputAction.move(to: DisplayPoint(x: 10, y: 20))
        let scroll = InputAction.scroll(at: DisplayPoint(x: 30, y: 40), deltaX: 0, deltaY: 2, modifiers: [])

        try await watched.runner.perform([move, Self.click, scroll], by: .agent, origin: .agent)

        #expect(
            watched.order.all.filter { !$0.hasPrefix("report") } == [
                "approach 10,20", "arrived 10,20", "perform move", "approach 600,500", "arrived 600,500",
                "perform click", "approach 30,40", "arrived 30,40", "perform scroll",
            ])
        #expect(watched.presenter.approached.map(\.kind) == [.move, .press(.left, count: 1), .scroll])
        await watched.end()
    }

    @Test func aPersonsInputDoesNotWaitForThePointer() async throws {
        let watched = try await watchedMachine()
        watched.presenter.holdApproaches()

        try await watched.runner.perform([Self.click], by: .window, origin: .person)

        #expect(watched.machine.performed == [Self.click])
        #expect(watched.presenter.approached.isEmpty)
        await watched.end()
    }

    @Test func keysAndTypingShowNothing() async throws {
        let watched = try await watchedMachine()

        try await watched.runner.perform(
            [.press(Keystroke(.a)), .type("hi"), .keyDown(.shift), .keyUp(.shift)], by: .agent, origin: .agent)

        #expect(watched.presenter.approached.isEmpty)
        await watched.end()
    }

    @Test func aTakeoverDuringTheGlideSendsNoClick() async throws {
        let watched = try await watchedMachine()
        watched.presenter.holdApproaches()
        let call = Task { try await watched.runner.perform([Self.click], by: .agent, origin: .agent) }
        try await eventually { watched.presenter.approached.count == 1 }

        await watched.runner.personUsedWindow()

        await #expect(throws: ServiceError.self) { try await call.value }
        #expect(watched.machine.performed.isEmpty)
        #expect(watched.machine.releases == 1)
        await watched.end()
    }

    @Test func aTakeoverStopsTypingAtTheNextKeyChange() async throws {
        let watched = try await watchedMachine()
        watched.machine.typeSlowly(every: .milliseconds(20))
        let text = String(repeating: "a", count: 100)
        let call = Task { try await watched.runner.perform([.type(text)], by: .agent, origin: .agent) }
        try await eventually { watched.machine.typed >= 5 }

        await watched.runner.personUsedWindow()
        let atTheTouch = watched.machine.typed

        await #expect(throws: ServiceError.self) { try await call.value }
        try await Task.sleep(for: .milliseconds(200))
        #expect(watched.machine.typed <= atTheTouch + 1)
        #expect(watched.machine.releases == 1)
        await watched.end()
    }

    // The input's end, the release, osmatesd's report and the window's state, then the call's error.
    @Test func aStopRunsInOrder() async throws {
        let watched = try await watchedMachine()
        watched.machine.typeSlowly(every: .milliseconds(20))
        let listener = Task {
            for await report in await watched.runner.reports() where report.control?.isPaused == true {
                watched.order.append("window paused")
                return
            }
        }
        let call = Task {
            do {
                try await watched.runner.perform(
                    [.type(String(repeating: "a", count: 100))], by: .agent, origin: .agent)
            } catch {
                watched.order.append("error")
                throw error
            }
        }
        try await eventually { watched.machine.typed >= 3 }

        await watched.runner.personUsedWindow()

        await #expect(throws: ServiceError.self) { try await call.value }
        await listener.value
        let takeover: Set = ["input ended", "release", "report the person used its window", "window paused", "error"]
        let steps = watched.order.all.filter(takeover.contains)
        let errorAt = try #require(steps.firstIndex(of: "error"))
        #expect(
            Array(steps.prefix(3)) == ["input ended", "release", "report the person used its window"], "\(steps)")
        #expect(errorAt >= 3, "\(steps)")
        #expect(steps.firstIndex(of: "window paused").map { $0 > 1 } == true, "\(steps)")
        var latest: MachineReport?
        for await report in await watched.runner.reports() {
            latest = report
            break
        }
        #expect(latest?.control?.isPaused == true)
        await watched.end()
    }

    // What the cancelled action pressed goes up through the stop's release alone.
    @Test func aCancelledActionLeavesItsCleanupToTheRelease() async throws {
        let watched = try await watchedMachine()
        watched.machine.typeSlowly(every: .milliseconds(20))
        let call = Task {
            try await watched.runner.perform([.type("ABCDEFGHIJKLMNOP")], by: .agent, origin: .agent)
        }
        try await eventually { watched.machine.typed >= 2 }

        await watched.runner.personUsedWindow()

        await #expect(throws: ServiceError.self) { try await call.value }
        #expect(watched.machine.performed == [.type("ABCDEFGHIJKLMNOP")])
        #expect(watched.machine.releases == 1)
        await watched.end()
    }

    @Test func theInterruptedCallSaysSoExactly() async throws {
        let watched = try await watchedMachine()
        watched.machine.typeSlowly(every: .milliseconds(20))
        let call = Task {
            try await watched.runner.perform([.type(String(repeating: "a", count: 100))], by: .agent, origin: .agent)
        }
        try await eventually { watched.machine.typed >= 2 }

        await watched.runner.personUsedWindow()

        let since = try #require(await watched.runner.control?.lease.pausedSince)
        do {
            try await call.value
            Issue.record("The call goes on after the person took control.")
        } catch {
            #expect(
                String(describing: error)
                    == "The person took control of “\(spec.name)” at \(ServiceError.clock(since)); this action stopped "
                    + "part way, and the keys and buttons it held were let go.")
            #expect(!String(describing: error).contains("control failed"))
        }
        await watched.end()
    }

    // Its input finished: the call answers as usual, and the next change is refused.
    @Test func aCallThatFinishedBeforeTheStopReturns() async throws {
        let watched = try await watchedMachine()
        watched.machine.holdInput()
        let call = Task { try await watched.runner.perform([.press(Keystroke(.a))], by: .agent, origin: .agent) }
        try await eventually { watched.machine.performed == [.press(Keystroke(.a))] }

        await watched.runner.personUsedWindow()
        watched.machine.releaseInput()

        try await call.value
        await #expect(throws: ServiceError.self) {
            try await watched.runner.perform([.press(Keystroke(.b))], by: .agent, origin: .agent)
        }
        await watched.end()
    }

    @Test func aTakeoverLetsAKeyHeldBetweenCallsUp() async throws {
        let watched = try await watchedMachine()
        try await watched.runner.perform([.keyDown(.w)], by: .agent, origin: .agent)

        await watched.runner.personUsedWindow()
        try await eventually { watched.machine.releases == 1 }

        do {
            try await watched.runner.perform([.keyUp(.w)], by: .agent, origin: .agent)
            Issue.record("A paused session's key up goes.")
        } catch {
            #expect(String(describing: error).contains("Keys and buttons this session held were let go."))
            #expect(String(describing: error).contains("Resume Agent"))
        }
        #expect(watched.machine.performed == [.keyDown(.w)])
        await watched.end()
    }

    @Test func aPresenterThatDoesNotAnswerHoldsInputAtMostItsLimit() async throws {
        let watched = try await watchedMachine(limit: .milliseconds(300))
        watched.presenter.neverAnswer()
        let started = ContinuousClock.now

        try await watched.runner.perform([Self.click], by: .agent, origin: .agent)

        let took = ContinuousClock.now - started
        #expect(took >= .milliseconds(250) && took < .seconds(2), "\(took)")
        #expect(watched.machine.performed == [Self.click])
        await watched.end()
    }

    // Within any 30 s an agent's approaches take at most the budget; then the pointer only takes its place. A loaded
    // Mac wakes the presenter late, so how many glide varies; the last approach to glide is cut at what is left, and
    // the fourth never glides.
    @Test func theApproachBudgetEnds() async throws {
        let watched = try await watchedMachine(budget: .milliseconds(300))
        watched.presenter.take(.milliseconds(110))

        for _ in 1...4 {
            try await watched.runner.perform([Self.click], by: .agent, origin: .agent)
        }

        let animated = watched.presenter.approached.map(\.animated)
        #expect(animated.count == 4 && animated.first == true && animated.last == false, "\(animated)")
        #expect(!animated.drop(while: { $0 }).contains(true), "\(animated)")
        await watched.end()
    }

    @Test func theApproachBudgetComesBackOnceItsWindowHasPassed() async throws {
        let watched = try await watchedMachine(budget: .milliseconds(300), window: .seconds(2))
        watched.presenter.take(.milliseconds(110))
        for _ in 1...4 {
            try await watched.runner.perform([Self.click], by: .agent, origin: .agent)
        }
        #expect(watched.presenter.approached.last?.animated == false)

        try await Task.sleep(for: .milliseconds(2100))
        try await watched.runner.perform([Self.click], by: .agent, origin: .agent)

        #expect(watched.presenter.approached.last?.animated == true)
        await watched.end()
    }

    // The call holds the input turn until the release alone, so that a stop before it, which waits for the turn, ends.
    @Test func aTakeoverBehindAnEarlierStopEndsTheCallItInterrupts() async throws {
        let watched = try await watchedMachine()
        watched.coordinator.holdsRecords = true
        await watched.runner.personTookControl()
        try await eventually { watched.coordinator.events.contains(.personTookControl) }
        try await watched.runner.showControl(ControlState(Self.lease))
        await watched.runner.personTookControl()
        try await watched.runner.showControl(ControlState(Self.lease))
        watched.machine.typeSlowly(every: .milliseconds(20))
        let call = Task {
            try await watched.runner.perform([.type(String(repeating: "a", count: 20))], by: .agent, origin: .agent)
        }
        try await eventually { watched.machine.typed >= 2 }

        await watched.runner.personTookControl()
        watched.coordinator.holdsRecords = false

        await #expect(throws: ServiceError.self) { try await call.value }
        #expect(watched.machine.typed < 20)
        try await eventually { watched.coordinator.events.filter { $0 == .personTookControl }.count == 3 }
        try await watched.runner.perform([.press(Keystroke(.b))], by: .window, origin: .person)
        await watched.end()
    }

    @Test func anEndedLeaseStopsInputInFlight() async throws {
        let watched = try await watchedMachine()
        watched.machine.typeSlowly(every: .milliseconds(20))
        let call = Task {
            try await watched.runner.perform([.type(String(repeating: "a", count: 100))], by: .agent, origin: .agent)
        }
        try await eventually { watched.machine.typed >= 2 }

        try await watched.runner.showControl(nil)

        await #expect(throws: ServiceError.controlEnded(machine: spec.name, interruptedInput: true)) {
            try await call.value
        }
        #expect(watched.machine.releases == 1)
        #expect(!watched.coordinator.events.contains(.personTookControl))
        await watched.end()
    }

    // The text is on the guest's clipboard, and no shortcut pastes it.
    @Test func aPasteInFlightPressesNoShortcutAfterATakeover() async throws {
        let (runner, machine, run, _) = try await clipboardMachine()
        try await eventually { await runner.clipboardStatus().channel == .ready(user: "me") }
        _ = try await runner.beginControl(ControlState(Self.lease))
        machine.guest.holdClipboardSets()
        let paste = Task { try await runner.perform([.paste("hello")], by: .agent, origin: .agent) }
        try await eventually { machine.guest.clipboardSets.count == 1 }

        await runner.personUsedWindow()
        machine.guest.releaseClipboardSets()

        await #expect(throws: ServiceError.self) { try await paste.value }
        #expect(!machine.performed.contains { if case .press = $0 { true } else { false } })
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func thePausedLeaseRefusesTheNextAgentInputAtOnce() async throws {
        let watched = try await watchedMachine()
        await watched.runner.personUsedWindow()
        let since = try #require(await watched.runner.control?.lease.pausedSince)

        await #expect(
            throws: ServiceError.controlPausedByPerson(machine: spec.name, since: since, interruptedInput: false)
        ) {
            try await watched.runner.perform([Self.click], by: .agent, origin: .agent)
        }
        #expect(watched.presenter.approached.isEmpty)
        await watched.end()
    }

    // Two of the agent's calls at once go one after the other, and neither is the person's (ADR-0085).
    @Test func parallelAgentCallsNeverTakeTheMachine() async throws {
        let watched = try await watchedMachine()
        let other = InputAction.click(at: DisplayPoint(x: 20, y: 30), button: .left, count: 1, modifiers: [])

        async let first: Void = watched.runner.perform([Self.click, .type("one")], by: .agent, origin: .agent)
        async let second: Void = watched.runner.perform([other, .type("two")], by: .agent, origin: .agent)
        _ = try await (first, second)

        #expect(Set(watched.machine.performed) == [Self.click, .type("one"), other, .type("two")])
        #expect(await watched.runner.control?.isPaused == false)
        #expect(!watched.coordinator.events.contains(.personTookControl))
        #expect(watched.machine.releases == 0)
        await watched.end()
    }

    // A command's takeover, as Take Control's, stops the agent without counting as the person's input.
    @Test func takeControlStopsTheAgentAsATouchDoes() async throws {
        let watched = try await watchedMachine()
        try await watched.runner.perform([.keyDown(.shift)], by: .agent, origin: .agent)

        await watched.runner.personTookControl()

        try await eventually { watched.machine.releases == 1 }
        try await eventually { watched.coordinator.events.contains(.personTookControl) }
        #expect(try await watched.runner.beginControl(ControlState(Self.lease)) == false)
        await watched.end()
    }
}
