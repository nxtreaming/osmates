import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0237: Start in Recovery, Start's Option alternate, for a shut-down macOS machine.
extension LibraryModelTests {
    @Test func startsAShutDownMacOSMachineInRecovery() async throws {
        let mac = try await macOS("mac")
        _ = try await machine("dev", display: DisplaySpec(width: 1280, height: 800))
        let model = makeModel()
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { item(model, "mac") != nil }

        #expect(item(model, "mac")?.canStartInRecovery == true)
        #expect(item(model, "dev")?.canStartInRecovery == false, "a Linux machine")
        await model.startInRecovery(try #require(item(model, "dev")))
        #expect(launcher.launched.isEmpty)

        await model.startInRecovery(try #require(item(model, "mac")))
        #expect(launcher.launched == [mac.id])
        let assignment = try await supervisor.checkIn(mac.id, worker: 7, control: control)
        #expect(assignment.spec.startsInRecovery)
        try await supervisor.report(.running, detail: nil, for: mac.id)
        try await eventually(timeout: .seconds(3)) { item(model, "mac")?.state == .running }
        #expect(item(model, "mac")?.canStartInRecovery == false, "a running machine")
        running.cancel()
    }
}
