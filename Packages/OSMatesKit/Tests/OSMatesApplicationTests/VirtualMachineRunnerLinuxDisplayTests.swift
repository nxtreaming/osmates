import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// A Linux X11 desktop does not follow its display's new size: the agent applies the mode and says which the guest
// shows (ADR-0136).
extension VirtualMachineRunnerDisplayTests {
    static let linuxDesktop = virtualization(.linux, DisplaySpec(width: 1280, height: 800))

    @Test func linuxRunsTheGuestStepWithAnAgent() async throws {
        let (runner, coordinator, run) = try await running(Self.linuxDesktop)
        try await settled(coordinator)
        let machine = try machine

        let result = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))

        #expect(result.outcome == .shown)
        #expect(result.guest == nil, "a Linux answer sets no guest state")
        #expect(machine.resizes == [DisplaySpec(width: 1600, height: 1000)])
        #expect(machine.guest.displays.last == DisplaySpec(width: 1600, height: 1000))
        #expect(machine.guest.displaysMayShowAnotherSize.allSatisfy { $0 })
        #expect(machine.guestStepMarks.suffix(2) == [.began(within: .seconds(2)), .ended(answered: true)])
        try await eventually { coordinator.events.contains(shows(1600, 1000)) }
        try await stop(run)
    }

    @Test func linuxWithoutAnAgentKeepsItsOutcome() async throws {
        let (runner, _, run) = try await running(Self.linuxDesktop, prepare: { $0.isReachable = false })
        let started = ContinuousClock.now

        let result = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))

        #expect(result.outcome == .shown, "an agentless guest, as the test guest, has today's outcome")
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(try machine.guest.displays.isEmpty && machine.guestStepMarks.isEmpty)
        try await stop(run)
    }

    // A resume after a pause or a running machine's snapshot is not an agent that connected.
    @Test func linuxWithoutAnAgentKeepsItsOutcomeAfterAPauseAndASnapshot() async throws {
        let (runner, coordinator, run) = try await running(Self.linuxDesktop, prepare: { $0.isReachable = false })
        let machine = try machine
        try await pause(coordinator)
        machine.emit(.resumed)
        try await eventually { coordinator.reportedStates.last == .running }
        #expect(try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000)).outcome == .shown)
        _ = try await runner.snapshot(into: URL(filePath: "/tmp/snapshot"), includingMemory: false).isWhole

        let result = try await runner.resizeDisplay(DisplaySpec(width: 1280, height: 800))

        #expect(result.outcome == .shown)
        #expect(machine.guest.displays.isEmpty && machine.guestStepMarks.isEmpty)
        #expect(machine.resizes == [DisplaySpec(width: 1600, height: 1000), DisplaySpec(width: 1280, height: 800)])
        try await stop(run)
    }

    @Test func aLinuxResizeWhileTheAgentRestartsWaits() async throws {
        let (runner, coordinator, run) = try await running(Self.linuxDesktop)
        try await settled(coordinator)
        let machine = try machine
        machine.guest.isReachable = false
        machine.guest.restartAgent()

        let result = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))

        #expect(result.outcome == .pending(reason: .noAgent))
        machine.guest.isReachable = true
        try await eventually { machine.guest.displays.last == DisplaySpec(width: 1600, height: 1000) }
        try await stop(run)
    }

    @Test func anOlderLinuxAgentIsNotNeeded() async throws {
        let (runner, coordinator, run) = try await running(Self.linuxDesktop, prepare: { $0.hasDisplaySet = false })
        try await agentConnected(coordinator)

        let result = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))

        #expect(result.outcome == .shown, "-32007, as a console or a Wayland desktop answers")
        // The sign-in's own step may still run.
        try await eventually { try machine.guestStepMarks.last == .ended(answered: false) }
        try await stop(run)
    }

    @Test func aLinuxGuestThatKeepsItsModeFails() async throws {
        let (runner, coordinator, run) = try await running(Self.linuxDesktop)
        try await settled(coordinator)
        let machine = try machine
        machine.guest.keptLinuxMode = (1024, 768)

        let result = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))

        #expect(
            result.outcome
                == .failed(reason: "The desktop keeps its 1024 x 768 mode: the guest did not take the new size."))
        #expect(result.guest == nil)
        #expect(machine.resizes.last == DisplaySpec(width: 1600, height: 1000), "the device keeps the new size")
        #expect(machine.guestStepMarks.last == .ended(answered: true), "an answer, whichever mode it names")
        machine.guest.keptLinuxMode = nil
        let back = try await runner.resizeDisplay(DisplaySpec(width: 1280, height: 800))
        #expect(back.outcome == .shown, "the target went back to the size before")
        try await stop(run)
    }

    @Test func aLinuxDesktopNotSignedInYetWaits() async throws {
        let (runner, coordinator, run) = try await running(
            Self.linuxDesktop,
            prepare: {
                $0.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
            })
        try await agentConnected(coordinator)
        let guest = try machine.guest

        let atLogin = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))

        #expect(atLogin.outcome == .pending(reason: .noDesktop))
        guest.signIn("me")
        try await eventually { guest.displays.last == DisplaySpec(width: 1600, height: 1000) }
        try await stop(run)
    }

    @Test func theDisplayIsBetweenSizesUntilTheGuestAnswers() async throws {
        let (runner, coordinator, run) = try await running(Self.linuxDesktop, guestStep: .milliseconds(300))
        try await settled(coordinator)
        let machine = try machine
        // The start's step has ended, and a loaded host may end the next before a look sees it open.
        try await eventually { machine.guestStepMarks.last == .ended(answered: true) }
        let marks = machine.guestStepMarks.count
        machine.guest.displaySetHangs = true

        let resize = Task { try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000)) }
        try await eventually { machine.guestStepMarks.count > marks }
        #expect(machine.guestStepMarks[marks] == .began(within: .milliseconds(300)))
        #expect(machine.resizes.last == DisplaySpec(width: 1600, height: 1000), "after the device's request")
        _ = try await resize.value

        #expect(machine.guestStepMarks.last == .ended(answered: false))
        try await stop(run)
    }

    @Test func aFailedLinuxSetNamesLinux() async throws {
        let (runner, coordinator, run) = try await running(Self.linuxDesktop, guestStep: .milliseconds(200))
        try await settled(coordinator)
        try machine.guest.displaySetHangs = true

        let result = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))

        #expect(
            result.outcome == .failed(reason: "Linux's display/set failed; the worker log has the guest agent's answer")
        )
        #expect(log.lines.withLock { $0 }.contains { $0.hasPrefix("Linux's display/set failed: ") })
        try await stop(run)
    }

    // The autologin's session takes the machine's size, which Xfce may not have chosen by itself.
    @Test func aSignInRunsTheLinuxStepAgain() async throws {
        let (_, coordinator, run) = try await running(
            Self.linuxDesktop,
            prepare: {
                $0.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
            })
        try await agentConnected(coordinator)
        let machine = try machine
        try await machine.perform([.move(to: DisplayPoint(x: 100, y: 100))])

        machine.guest.signIn("me")

        try await eventually { machine.guest.displays == [DisplaySpec(width: 1280, height: 800)] }
        #expect(machine.guest.displaysMayShowAnotherSize == [true])
        #expect(machine.resizes.isEmpty, "the device has the size")
        #expect(machine.performed == [.move(to: DisplayPoint(x: 100, y: 100))], "no pointer placed at the same size")
        try await stop(run)
    }
}
