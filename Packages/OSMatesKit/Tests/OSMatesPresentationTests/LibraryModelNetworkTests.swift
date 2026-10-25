import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0078: Start Without Network beside a failure the host's network caused, and a running guest's network warning.
extension LibraryModelTests {
    static let hung = HostNetworkProblem(step: .createNetwork, cause: .noAnswer(afterMilliseconds: 8000))

    @Test func startsOnceWithoutTheNetworkAfterItFailed() async throws {
        let dev = try await machine("dev")
        try await runMachine(dev)
        try await supervisor.report(.failed, detail: Self.hung.description, networkProblem: Self.hung, for: dev.id)
        launcher.exit(7)
        let model = makeModel()
        let running = try await run(model)

        let failed = try #require(item(model, "dev"))
        #expect(failed.canStartWithoutNetwork && failed.networkProblem == Self.hung)
        launcher.nextWorker = 8
        await model.startWithoutNetwork(failed)
        let assignment = try await supervisor.checkIn(dev.id, worker: 8, control: control)
        #expect(assignment.spec.network == nil)
        running.cancel()
    }

    @Test func anOrdinaryFailureCannotStartWithoutTheNetwork() async throws {
        let dev = try await machine("dev")
        try await runMachine(dev)
        try await supervisor.report(.failed, detail: "It broke.", for: dev.id)
        let model = makeModel()
        let running = try await run(model)

        #expect(item(model, "dev")?.canStartWithoutNetwork == false)
        running.cancel()
    }

    @Test func showsWhatWarnsOfARunningGuestsNetwork() async throws {
        let dev = try await machine("dev")
        try await runMachine(dev)
        let model = makeModel()
        let running = try await run(model)

        try await supervisor.record(.networkChanged(.isolated(reason: "x")), for: dev.id)
        try await until { item(model, "dev")?.shownNetwork == .isolated(reason: "x") }
        try await supervisor.record(.networkChanged(.unchecked(reason: "y")), for: dev.id)
        try await until { item(model, "dev")?.network == .unchecked(reason: "y") }
        #expect(item(model, "dev")?.shownNetwork == nil)
        try await supervisor.record(.networkChanged(.off), for: dev.id)
        try await until { item(model, "dev")?.shownNetwork == .off }
        running.cancel()
    }
}
