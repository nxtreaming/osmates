import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// A firmware update's wait for Windows in the worker: the agent's answer, else what the screen shows while it is
// silent, BitLocker's screen in any language, a stop code, or update work that keeps the wait going (ADR-0172).
extension VirtualMachineRunnerTests {
    static func bootTiming(longest: Duration = .seconds(30)) -> VirtualMachineRunner.Timing {
        var timing = windowsTiming()
        timing.windowsBootPoll = .milliseconds(50)
        timing.windowsLongestBoot = longest
        return timing
    }

    // The agent answers no more, as before Windows' agent starts. Its first connection ended first, so that no try in
    // flight connects it again.
    func silencesTheAgent(of machine: FakeMachine, runner: VirtualMachineRunner) async throws {
        try await eventually { await runner.agentStatus().guest != nil }
        machine.refuseGuestAgentConnections(100_000)
        machine.guest.disconnect()
        try await eventually { (try? await runner.waitForAgent(upTo: .milliseconds(50)))?.agent == nil }
    }

    @Test func endsOnceTheAgentAnswers() async throws {
        let (runner, machine, run, _) = try await windowsMachine(timing: Self.bootTiming())
        try await eventually { await runner.agentStatus().guest != nil }
        machine.guest.bitLockerVolume = BitLockerStatus(
            present: true, conversion: 1, protection: 1, tpmProtector: true)

        #expect(try await runner.waitForWindowsBoot(timeout: .seconds(5)) == .agentAnswered)
        #expect(try await runner.bitLocker(.suspend(reboots: 1)) == .suspended(reboots: 1))
        #expect(machine.guest.bitLockerRequests == [.suspend(reboots: 1)])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(arguments: [
        ["BitLocker recovery", "Enter the recovery key for this drive"],
        ["BitLocker-Wiederherstellung"], ["Enter the PIN to unlock this drive", "BitLocker"],
    ])
    func readsBitLockersScreen(_ lines: [String]) async throws {
        let recognizer = FakeTextRecognizer(lines.map(FakeTextRecognizer.line))
        let (runner, machine, run, _) = try await windowsMachine(recognizer: recognizer, timing: Self.bootTiming())
        try await silencesTheAgent(of: machine, runner: runner)

        #expect(try await runner.waitForWindowsBoot(timeout: .seconds(5)) == .bitLockerScreen)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func readsAStopCode() async throws {
        let recognizer = FakeTextRecognizer(Self.stopCode)
        let (runner, machine, run, _) = try await windowsMachine(recognizer: recognizer, timing: Self.bootTiming())
        try await silencesTheAgent(of: machine, runner: runner)

        let ended = try await runner.waitForWindowsBoot(timeout: .seconds(5))
        #expect(ended == .stopCode(WindowsStopCode(name: "INACCESSIBLE_BOOT_DEVICE", code: 0x7B)), "\(ended)")
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func updateWorkKeepsTheWaitGoingToTheLongest() async throws {
        let recognizer = FakeTextRecognizer(Self.updates19)
        let (runner, machine, run, _) = try await windowsMachine(
            recognizer: recognizer, timing: Self.bootTiming(longest: .seconds(2)))
        try await silencesTheAgent(of: machine, runner: runner)

        let started = ContinuousClock.now
        #expect(try await runner.waitForWindowsBoot(timeout: .milliseconds(300)) == .noAgent(updateWorkShown: true))
        #expect(ContinuousClock.now - started >= .seconds(1.5))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func endsWithoutTheAgentAtItsTimeout() async throws {
        let (runner, machine, run, _) = try await windowsMachine(timing: Self.bootTiming())
        try await silencesTheAgent(of: machine, runner: runner)

        #expect(try await runner.waitForWindowsBoot(timeout: .milliseconds(300)) == .noAgent(updateWorkShown: false))
        machine.finish(with: .stopped)
        await run.value
    }
}
