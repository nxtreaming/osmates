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
}
