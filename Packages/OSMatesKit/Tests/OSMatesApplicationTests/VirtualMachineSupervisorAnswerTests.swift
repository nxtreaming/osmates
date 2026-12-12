import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// osmatesd answers when a worker does not, and a display macOS does not draw (ADR-0071).
extension VirtualMachineSupervisorTests {
    // The domain's bounds, on a clock only the test moves.
    func answeringSupervisor(
        thumbnailReuse: Duration = .seconds(2), clock: ManualClock = ManualClock()
    ) -> VirtualMachineSupervisor {
        let timing = VirtualMachineSupervisor.Timing(
            signInSettle: .milliseconds(100), signInQuiet: .milliseconds(1), signInVerification: .seconds(1),
            rejoinGrace: .milliseconds(50), thumbnailReuse: thumbnailReuse, screenshotAnswer: .milliseconds(300),
            quickAnswer: .milliseconds(100), logAnswer: .seconds(1), signInFocus: .milliseconds(500),
            signInFocusRound: .milliseconds(20), clock: clock)
        return VirtualMachineSupervisor(
            networks: networks, launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: processes, processIdentifier: 100, version: "1.0", timing: timing)
    }

    func isNotAnswering(_ error: any Error, call: String, isInput: Bool = false) -> Bool {
        guard case .workerNotAnswering(let machine, let named, _, let worker, let input) = error as? ServiceError
        else { return false }
        return machine == "dev" && named == call && worker == 7 && input == isInput
    }

    // A machine with a display, whose worker is 7.
    func displayMachine(_ supervisor: VirtualMachineSupervisor) async throws -> VirtualMachineSpec {
        var spec = Fixtures.spec(name: "dev")
        spec.display = DisplaySpec(width: 1024, height: 768)
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)
        return spec
    }

    // Each call's bound passes only as the test moves the clock past it.
    @Test func answersWhenAWorkerDoesNot() async throws {
        let clock = ManualClock()
        let supervisor = answeringSupervisor(clock: clock)
        let machine = try await displayMachine(supervisor)
        control.hang("screenshot")
        control.hang("perform")
        control.hang("guest")
        defer {
            control.answer("screenshot")
            control.answer("perform")
            control.answer("guest")
        }

        var started = clock.now
        let screenshot = Task { try await supervisor.screenshot(of: machine.id) }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(299))
        #expect(clock.sleepers == 1, "not before its bound")
        clock.advance(by: .milliseconds(1))
        await #expect { try await screenshot.value } throws: { isNotAnswering($0, call: "the screenshot") }
        #expect(started.duration(to: clock.now) < .seconds(5))

        started = clock.now
        let click = InputAction.click(at: DisplayPoint(x: 1, y: 1), button: .left, count: 1, modifiers: [])
        let clicking = Task { try await supervisor.perform([click], on: machine.id) }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: InputAction.answerBound([click]) + .seconds(10) - .milliseconds(1))
        #expect(clock.sleepers == 1, "not before its bound")
        clock.advance(by: .milliseconds(1))
        await #expect { try await clicking.value } throws: { isNotAnswering($0, call: "the input", isInput: true) }
        #expect(started.duration(to: clock.now) >= InputAction.answerBound([click]))
        // The worker still owes the first input, so the next is not sent, before its own bound.
        started = clock.now
        await #expect { try await supervisor.perform([click], on: machine.id) } throws: { error in
            guard case .inputNotSent(let name, let unanswered, let worker) = error as? ServiceError else {
                return false
            }
            let text = (error as? ServiceError)?.description ?? ""
            return name == "dev" && worker == 7 && unanswered >= InputAction.answerBound([click])
                && text.hasPrefix("The worker of dev has not answered an earlier input for ")
                && text.hasSuffix(
                    ", so this input was not sent; its log: log show --last 10m --predicate 'processIdentifier == 7'.")
        }
        #expect(started.duration(to: clock.now) < .milliseconds(300))
        #expect(control.performed.isEmpty)

        started = clock.now
        let request = Task { try await supervisor.guest(.info, in: machine.id) }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: GuestRequest.info.answerBound - .milliseconds(1))
        #expect(clock.sleepers == 1, "not before its bound")
        clock.advance(by: .milliseconds(1))
        await #expect { try await request.value } throws: { isNotAnswering($0, call: "the guest request") }
        #expect(started.duration(to: clock.now) >= GuestRequest.info.answerBound)
    }

    // Reading a worker's log scans the Mac's unified log, which takes longer than a quick answer.
    @Test func waitsForAWorkersLogPastAQuickAnswer() async throws {
        let clock = ManualClock()
        let supervisor = answeringSupervisor(clock: clock)
        _ = try await displayMachine(supervisor)
        control.hang("workerLog")
        let answered = Task { try await supervisor.log(.worker, of: "dev", limit: 100) }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(300))
        control.answer("workerLog")

        #expect(try await answered.value == "worker log")

        control.hang("workerLog")
        defer { control.answer("workerLog") }
        let started = clock.now
        let unanswered = Task { try await supervisor.log(.worker, of: "dev", limit: 100) }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(999))
        #expect(clock.sleepers == 1, "not before its bound")
        clock.advance(by: .milliseconds(1))
        await #expect { try await unanswered.value } throws: { isNotAnswering($0, call: "its log") }
        #expect(started.duration(to: clock.now) >= .seconds(1))
    }

    // A click sent while a long text types waits for it in the worker, and its bound counts the text's: the clock
    // passes the click's own bound and stays within the text's.
    @Test func inputDeadlineCountsTheInputAhead() async throws {
        let clock = ManualClock()
        let supervisor = answeringSupervisor(clock: clock)
        let machine = try await displayMachine(supervisor)
        let text = String(repeating: "abcdefghij", count: 100)
        let click = InputAction.click(at: DisplayPoint(x: 1, y: 1), button: .left, count: 1, modifiers: [])
        let clickAlone = InputAction.answerBound([click]) + .seconds(10)
        let typed = InputAction.answerBound([.type(text)]) + .seconds(10)
        #expect(typed > clickAlone + .seconds(1))
        control.hang("perform")
        let typing = Task { try await supervisor.perform([.type(text)], on: machine.id) }
        try await eventually { clock.sleepers == 1 }
        let clicking = Task { try await supervisor.perform([click], on: machine.id) }
        try await eventually { clock.sleepers == 2 }
        clock.advance(by: clickAlone + .seconds(1))
        #expect(clock.sleepers == 2, "neither bound has passed")
        control.answer("perform")

        try await typing.value
        try await clicking.value
        #expect(control.performed.count == 2)
    }

    // A session's end goes as input (ADR-0074 point 3): it waits past its own 0.5 s for the text typing ahead of it,
    // and is not sent while an earlier input is past its bound.
    @Test func aCallersEndGoesAsInput() async throws {
        let clock = ManualClock()
        let supervisor = answeringSupervisor(clock: clock)
        let machine = try await displayMachine(supervisor)
        let agent = InputCaller.client(UUID())
        try await supervisor.perform([.keyDown(.shift)], on: machine.id, by: agent, frame: nil)
        control.hang("perform")
        control.hang("callerEnded")
        let text = String(repeating: "abcdefghij", count: 100)
        let typing = Task { try await supervisor.perform([.type(text)], on: machine.id) }
        try await eventually { clock.sleepers == 1 }
        let ending = Task {
            await supervisor.sessionEnded(agent)
            return clock.now
        }
        try await eventually { clock.sleepers == 2 }
        clock.advance(by: .seconds(20))
        #expect(clock.sleepers == 2, "the end waits past its own bound for the text ahead")
        let answered = clock.now
        control.answer("perform")
        control.answer("callerEnded")

        try await typing.value
        #expect(await ending.value >= answered)
        #expect(control.endedCallers == [agent])

        control.hang("perform")
        defer { control.answer("perform") }
        let pressing = Task { try await supervisor.perform([.keyDown(.shift)], on: machine.id, by: agent, frame: nil) }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: InputAction.answerBound([.keyDown(.shift)]) + .seconds(10))
        await #expect { try await pressing.value } throws: {
            isNotAnswering($0, call: "the input", isInput: true)
        }
        await supervisor.sessionEnded(agent)
        #expect(control.endedCallers == [agent])
    }

    @Test func aWorkerThatDoesNotShowItsWindowAnswersAtTheQuickBound() async throws {
        let clock = ManualClock()
        let supervisor = answeringSupervisor(clock: clock)
        let machine = try await displayMachine(supervisor)
        control.hang("showWindow")
        defer { control.answer("showWindow") }

        let started = clock.now
        let showing = Task { try await supervisor.showWindow(of: machine.id) }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(99))
        #expect(clock.sleepers == 1, "not before its bound")
        clock.advance(by: .milliseconds(1))
        await #expect { try await showing.value } throws: {
            isNotAnswering($0, call: "the request to show its window")
        }
        let took = started.duration(to: clock.now)
        #expect(took >= .milliseconds(100) && took < .seconds(5), "\(took)")
    }

    @Test func deadlinesStandStillWhilePaused() async throws {
        let clock = ManualClock()
        let supervisor = answeringSupervisor(clock: clock)
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)
        control.guest.endless = ["cat"]
        let process = GuestProcessID.makeProcess()
        _ = try await supervisor.guest(
            .startProcess(GuestProcessRequest(["cat"]), id: process, again: false), in: machine.id)
        try await supervisor.report(.paused, detail: PauseReason.person.description, for: machine.id)
        control.hang("guest")
        defer { control.answer("guest") }
        let bound = GuestRequest.waitForProcess(process: process, wait: .zero).answerBound

        let started = clock.now
        let read = Task {
            try await supervisor.guest(.waitForProcess(process: process, wait: .zero), in: machine.id)
        }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(600))
        try await supervisor.report(.running, detail: nil, for: machine.id)
        // Past the bound counted from the request, the pause added to it: the request waits again for the rest.
        clock.advance(by: bound - .milliseconds(1))
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(1))

        await #expect { try await read.value } throws: { isNotAnswering($0, call: "the guest request") }
        #expect(started.duration(to: clock.now) >= .milliseconds(600) + bound)
    }

    // A snapshot of a running machine holds the guest while the machine stays running.
    @Test func deadlinesStandStillWhileASnapshotHolds() async throws {
        let clock = ManualClock()
        let supervisor = answeringSupervisor(clock: clock)
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)
        control.guest.endless = ["cat"]
        let process = GuestProcessID.makeProcess()
        _ = try await supervisor.guest(
            .startProcess(GuestProcessRequest(["cat"]), id: process, again: false), in: machine.id)
        control.hang("snapshot")
        control.hang("guest")
        defer {
            control.answer("guest")
            control.answer("snapshot")
        }
        let snapshot = Task {
            try await supervisor.createSnapshot(of: machine.name, named: "held", includingMemory: false)
        }
        try await eventually { control.held("snapshot") == 1 }
        let bound = GuestRequest.waitForProcess(process: process, wait: .zero).answerBound

        let started = clock.now
        let read = Task {
            try await supervisor.guest(.waitForProcess(process: process, wait: .zero), in: machine.id)
        }
        try await eventually { control.held("guest") == 1 && clock.sleepers == 1 }
        clock.advance(by: .milliseconds(600))
        control.answer("snapshot")
        _ = try await snapshot.value
        // Past the bound counted from the request, the hold added to it: the request waits again for the rest.
        clock.advance(by: bound - .milliseconds(1))
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(1))

        await #expect { try await read.value } throws: { isNotAnswering($0, call: "the guest request") }
        #expect(started.duration(to: clock.now) >= .milliseconds(600) + bound)
    }

    @Test func assignsAWorkerItsWindowAsAsked() async throws {
        let supervisor = makeSupervisor()
        let closed = try await libraryMachine(supervisor)
        let shown = try await libraryMachine(supervisor, name: "shown")
        _ = try await supervisor.startMachine(named: closed.name, options: StartOptions(opensWindow: false))
        _ = try await supervisor.startMachine(named: shown.name, options: StartOptions(opensWindow: true))

        #expect(try await !supervisor.checkIn(closed.id, worker: 7, control: control).opensWindow)
        #expect(try await supervisor.checkIn(shown.id, worker: 8, control: control).opensWindow)
    }

    @Test func repeatableRequestsToAStoppedMachineAnswerLost() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)
        try await supervisor.report(.stopped, detail: "The guest shut down.", for: machine.id)

        await #expect(throws: ServiceError.guestProcessLost("dev is stopped: The guest shut down.")) {
            try await supervisor.guest(.waitForProcess(process: "9f86d081884c7d65", wait: .zero), in: machine.id)
        }
    }

    // Nothing of the screen can be seen, so fixed waits stand in for its frames; the agent still verifies. The domain's
    // waits end apart from the bounds of the calls between them, on a clock only the test moves.
    @Test func signsInWithFixedWaitsWhileUndrawn() async throws {
        let clock = ManualClock()
        let supervisor = answeringSupervisor(clock: clock)
        let timing = await supervisor.timing
        let (before, after) = (timing.signInUndrawnBefore, timing.signInUndrawnAfter)
        let machine = try await macOSMachine()
        try await run(machine, in: supervisor, worker: 11)
        control.undrawn = "macOS drew no frame of mac's window for 9 s: the Mac's displays are asleep."
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        let guest = control.guest
        control.onPerform = { actions in
            if actions.contains(.press(Keystroke(.return))) {
                guest.session = GuestSessionState(isGraphical: true, user: "me", isLocked: false)
            }
        }
        let performed = control.performed.count
        let waits = control.displayWaits.count
        let started = clock.now

        let signingIn = Task { try await supervisor.signIn("mac", assumingLocked: false) }
        defer { signingIn.cancel() }
        #expect(await clock.untilSleeper(dueAt: started.advanced(by: before)))
        #expect(control.performed.count == performed, "nothing before the first wait")
        clock.advance(by: before)
        #expect(await clock.untilSleeper(dueAt: started.advanced(by: before + after)))
        #expect(Array(control.performed.dropFirst(performed)) == [.press(Keystroke(.control))])
        clock.advance(by: after)
        let verification = try await Self.value(of: signingIn)

        #expect(verification.status == .verified)
        #expect(started.duration(to: clock.now) == before + after)
        #expect(
            Array(control.performed.dropFirst(performed))
                == [.press(Keystroke(.control)), .type("secret"), .press(Keystroke(.return))])
        #expect(control.displayWaits.count == waits)
    }

    // Windows' agent says where its keys go, so an undrawn window takes no fixed waits and gets no note.
    @Test func aWindowsSignInReadsTheFocusWhileUndrawn() async throws {
        let supervisor = answeringSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        control.undrawn = "macOS drew no frame of win's window for 9 s: the Mac's displays are asleep."
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        control.guest.setLoginFocus([.passwordBox])
        let before = control.performed.count
        let waits = control.displayWaits.count

        let verification = try await supervisor.signIn("win", assumingLocked: false)

        #expect(verification.status == .failed)
        #expect(!verification.evidence.contains("could not see the screen"))
        #expect(Array(control.performed.dropFirst(before)) == Self.windowsSignIn)
        #expect(control.displayWaits.count == waits)
    }

    @Test func refusesSignInWhereInputIsRefused() async throws {
        let supervisor = answeringSupervisor()
        let machine = try await windowsMachine(supervisor)
        try await run(machine, in: supervisor, worker: 11)
        let reason = "macOS drew no frame of win's window for 9 s: the Mac's displays are asleep."
        control.undrawn = reason
        control.refusesInputWhileUndrawn = true
        control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)

        await #expect(throws: ServiceError.displayNotDrawn(reason)) {
            try await supervisor.signIn("win", assumingLocked: false)
        }
    }

    @Test func thumbnailsServeTheKeptOneWhileUndrawn() async throws {
        let supervisor = makeSupervisor(thumbnailReuse: .milliseconds(10))
        var spec = Fixtures.spec()
        spec.display = DisplaySpec(width: 1024, height: 768)
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)
        let kept = try #require(try await supervisor.thumbnail(of: spec.id))

        control.failScreenshots(with: ServiceError.displayNotDrawn("macOS drew no frame of alpine's window for 9 s."))
        try await Task.sleep(for: .milliseconds(20))

        #expect(try await supervisor.thumbnail(of: spec.id) == kept)
    }

    // A worker that does not answer a thumbnail gets the screenshot's bound, and the kept one is served.
    @Test func thumbnailsServeTheKeptOneWhenTheWorkerDoesNotAnswer() async throws {
        let clock = ManualClock()
        let supervisor = answeringSupervisor(thumbnailReuse: .milliseconds(10), clock: clock)
        let machine = try await displayMachine(supervisor)
        let kept = try #require(try await supervisor.thumbnail(of: machine.id))
        control.hang("screenshot")
        defer { control.answer("screenshot") }
        try await Task.sleep(for: .milliseconds(20))

        let started = clock.now
        let thumbnail = Task { try await supervisor.thumbnail(of: machine.id) }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(299))
        #expect(clock.sleepers == 1, "not before its bound")
        clock.advance(by: .milliseconds(1))
        #expect(try await thumbnail.value == kept)
        let took = started.duration(to: clock.now)
        #expect(took >= .milliseconds(300) && took < .seconds(5), "\(took)")
    }
    // Readiness waits past its timeout for a guest that writes to its disks before its agent first answers, and ends
    // at it with the reason when the guest writes nothing.
    @Test func readinessWaitsPastItsTimeoutWhileTheGuestWrites() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)
        control.agentSilence = GuestSilence(
            agentSilentFor: .seconds(90), sinceWrite: .milliseconds(50), quietFor: .milliseconds(50),
            answeredSinceStart: false)
        let answers = Task {
            try await Task.sleep(for: .milliseconds(700))
            control.agentSilence = nil
        }
        defer { answers.cancel() }

        let started = ContinuousClock.now
        var info = try await supervisor.readyGuest(machine.id, timeout: .milliseconds(300)).info

        #expect(ContinuousClock.now - started >= .milliseconds(600))
        // The guest's clock as it answered.
        info.time = nil
        #expect(info == FakeGuestAgent.info)
    }

    // The worker's verdict comes a moment after the agent's answer, and a run takes it at its next look, well within
    // the half second it once waited between looks (ADR-0162). The bound on the time is loose: a loaded test run
    // stretches the looks.
    @Test func readinessTakesTheVerdictSoonAfterItComes() async throws {
        #expect(VirtualMachineSupervisor.readinessPoll < .milliseconds(500))
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)
        control.readiness = nil
        let verdict = GuestReadiness(network: .connected, clock: .synced(offset: .milliseconds(3)))
        let started = ContinuousClock.now
        let checks = Task {
            try await Task.sleep(for: .milliseconds(50))
            control.readiness = verdict
        }
        defer { checks.cancel() }

        let ready = try await supervisor.readyGuest(machine.id, timeout: .seconds(5))

        let took = ContinuousClock.now - started
        #expect(ready.readiness == verdict)
        #expect(took >= .milliseconds(50) && took < .seconds(4), "\(took)")
    }

    // The wait ends at its rule's bound, not at its next note 30 s on.
    @Test func aWaitForTheAgentEndsAtItsBound() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)
        control.agentSilentSince = .now
        let rule = GuestWait(stall: .milliseconds(500), cap: nil, kind: .readiness)

        let started = ContinuousClock.now
        await #expect {
            try await supervisor.waitForGuest(machine.id, rule: rule, firstNote: .milliseconds(100))
        } throws: { error in
            guard case .guestAgentUnavailable(let reason) = error as? ServiceError else { return false }
            return reason.hasPrefix("Nothing answered in the guest. The guest agent has not answered for")
        }
        let took = ContinuousClock.now - started
        #expect(took >= .milliseconds(500) && took < .seconds(15), "\(took)")
    }

    @Test func readinessEndsAtItsTimeoutWithoutWrites() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)
        control.agentSilence = GuestSilence(
            agentSilentFor: .seconds(1), quietFor: .seconds(1), answeredSinceStart: false,
            problem: "nothing listens on the agent's port")

        await #expect {
            _ = try await supervisor.readyGuest(machine.id, timeout: .milliseconds(300))
        } throws: { error in
            guard case .guestAgentUnavailable(let reason) = error as? ServiceError else { return false }
            return reason.hasPrefix(
                "Nothing answered in the guest. The guest agent has not answered since the guest "
                    + "started 1 second ago.") && reason.contains("nothing listens on the agent's port")
        }
    }
}
