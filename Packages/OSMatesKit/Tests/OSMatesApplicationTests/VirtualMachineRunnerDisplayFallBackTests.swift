import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0114: the engine's report of the firmware framebuffer counts once the agent answers after it, so a stop screen is
// none; a run on the basic display keeps the firmware's size.
extension VirtualMachineRunnerDisplayTests {
    func fellBack(_ coordinator: FakeWorkerCoordinator) -> [String] {
        coordinator.events.compactMap { if case .displayFellBack(let reason) = $0 { reason } else { nil } }
    }

    @Test func recordsAFallBackOnceTheAgentAnswersAfterItAndTheRecovery() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        let reports = LatestReport(await runner.reports())

        try machine.show(.firmware)
        try await eventually { fellBack(coordinator) == [VirtualMachineRunner.gpuStopped] }
        try await eventually { reports.report?.showsBasicDisplay == true }
        try machine.show(.gpu)
        try await eventually { coordinator.events.contains(.displayRecovered) }
        try await eventually { reports.report?.showsBasicDisplay == false }
        try await stop(run)
    }

    // Windows' stop screen: the agent is silent from the crash to the reset.
    @Test func aReportTheAgentDoesNotAnswerBeforeARestartIsNoFallBack() async throws {
        let (_, coordinator, run) = try await running()
        try await settled(coordinator)
        let guest = try machine.guest

        guest.answering = .silent
        try await Task.sleep(for: .milliseconds(100))
        try machine.show(.firmware)
        try await Task.sleep(for: .milliseconds(200))
        try machine.emit(.restarted(lastScreen: nil))
        try await Task.sleep(for: .milliseconds(100))
        guest.answerAgain()
        try await Task.sleep(for: .milliseconds(300))

        #expect(fellBack(coordinator).isEmpty)
        try await stop(run)
    }

    @Test func nothingWhileTheMachineShutsDown() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        try machine.guest.powerOffOutcome = .ignored

        Task { await runner.shutDown() }
        try await eventually(timeout: .seconds(30)) { try machine.guest.powerOffs > 0 }
        try machine.show(.firmware)
        try await Task.sleep(for: .milliseconds(300))

        #expect(fellBack(coordinator).isEmpty)
        try await stop(run)
    }

    // A login screen on the firmware framebuffer 10 seconds on: the GPU's driver never drew in this boot.
    @Test func aLoginScreenOnTheFirmwareFramebufferIsADriverThatDidNotStart() async throws {
        let (_, coordinator, run) = try await running(gpuDrawsAfterLogin: .milliseconds(100)) { guest in
            guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        }
        try machine.displaySource = .firmware
        try await eventually { fellBack(coordinator) == [VirtualMachineRunner.gpuDidNotStart] }
        try await Task.sleep(for: .milliseconds(200))
        try machine.guest.signIn("me")
        try await eventually { coordinator.events.contains(.signedIn(user: "me")) }
        try await Task.sleep(for: .milliseconds(200))

        #expect(fellBack(coordinator).count == 1, "once a boot")
        try await stop(run)
    }

    // The engine reports the GPU's first frame in a boot, which ends a fall back the login screen found.
    @Test func aGPUThatDrawsAfterTheLoginFallBackIsARecovery() async throws {
        let (runner, coordinator, run) = try await running(gpuDrawsAfterLogin: .milliseconds(100)) { guest in
            guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        }
        let reports = LatestReport(await runner.reports())
        try machine.displaySource = .firmware
        try await eventually { fellBack(coordinator) == [VirtualMachineRunner.gpuDidNotStart] }
        try await eventually { reports.report?.showsBasicDisplay == true }

        try machine.show(.gpu)
        try await eventually { coordinator.events.contains(.displayRecovered) }
        try await eventually { reports.report?.showsBasicDisplay == false }
        try await stop(run)
    }

    @Test func aGPUThatDrawsWithinTheWaitIsNoFallBack() async throws {
        let (_, coordinator, run) = try await running(gpuDrawsAfterLogin: .milliseconds(200)) { guest in
            guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        }
        try machine.displaySource = .firmware
        try await eventually { coordinator.events.contains(.loginScreen) }
        try machine.show(.gpu, reporting: false)
        try await Task.sleep(for: .milliseconds(400))

        #expect(fellBack(coordinator).isEmpty)
        try await stop(run)
    }

    @Test func aBasicDisplayRunKeepsTheFirmwaresSize() async throws {
        var spec = Self.spec()
        spec.basicDisplay = true
        let (runner, coordinator, run) = try await running(spec)
        try await agentConnected(coordinator)
        let reports = LatestReport(await runner.reports())

        do {
            _ = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))
            Issue.record("resized")
        } catch ServiceError.invalidInput(let reason) {
            #expect(reason.hasPrefix("win runs on its basic display, which keeps the firmware's size"), "\(reason)")
        }
        #expect(try machine.resizes.isEmpty && machine.guest.displays.isEmpty)
        try await eventually { reports.report?.isBasicDisplay == true && reports.report?.showsBasicDisplay == true }
        try await stop(run)
    }
}
