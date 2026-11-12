import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesXPC

// The worker hands osmatesd's input to its machine's control with the caller, the origin and the frame (ADR-0108).
@Suite(.timeLimit(.minutes(1))) struct XPCWorkerCoordinatorTests {
    @Test func aPerformReachesTheControlWithItsFrame() async throws {
        let control = FakeMachineControl()
        let caller = InputCaller.client(UUID())
        let frame = control.frame

        let reply = try await XPCWorkerCoordinator.reply(
            to: .perform([.keyDown(.shift)], by: caller, origin: .agent, frame: frame), from: control)

        guard case .done = reply else {
            Issue.record("Replied \(reply)")
            return
        }
        #expect(control.performedFrames == [frame])
        #expect(control.performers == [caller] && control.inputOrigins == [.agent])
    }

    // Each display request names its display, counted from 0 (ADR-0188).
    @Test func displayRequestsReachTheControlWithTheirDisplay() async throws {
        let control = FakeMachineControl()

        let reply = try await XPCWorkerCoordinator.reply(to: .screenshot(maxPixelSize: nil, display: 2), from: control)
        _ = try await XPCWorkerCoordinator.reply(to: .displayState(display: 1), from: control)
        _ = try await XPCWorkerCoordinator.reply(
            to: .waitForDisplay(.stable(quiet: .milliseconds(10)), timeout: .seconds(1), display: 3), from: control)

        guard case .screenshot(let shot) = reply else {
            Issue.record("Replied \(reply)")
            return
        }
        #expect(shot.display == 2)
        #expect(control.askedDisplays == [2, 1, 3], "the wait reads its own display")
    }
}
