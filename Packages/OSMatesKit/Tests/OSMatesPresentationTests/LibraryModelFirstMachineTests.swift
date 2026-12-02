import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0106: the welcome's first machine starts once its creation joins the library stopped, once, and not after the
// creation failed or went or the person acted first.
extension LibraryModelTests {
    @Test func aMarkedCreationThatJoinsStoppedStartsOnce() async throws {
        let model = makeModel()
        let running = try await run(model)

        model.startWhenCreated("dev")
        #expect(model.startsItself(VirtualMachineID(), named: "dev"))
        await model.creationStarted(try await jobs.startJob(.createMachine(request("dev"))))

        try await eventually(timeout: .seconds(3)) { launcher.launched.count == 1 }
        let dev = try #require(item(model, "dev"))
        #expect(launcher.launched == [dev.id])
        #expect(!model.startsWhenCreated("dev"))
        // Its ready notice is the library's to skip (ADR-0110 point 9); a later machine of its name is not.
        #expect(model.startsItself(dev.id, named: "dev"))
        #expect(!model.startsItself(VirtualMachineID(), named: "dev"))
        #expect(model.selection == dev.id)
        try await model.reloadListing()
        try await Task.sleep(for: .milliseconds(100))
        #expect(launcher.launched == [dev.id], "started once")
        running.cancel()
    }

    @Test func aCreationWhoseJobFailsIsForgotten() async throws {
        await images.setFailure(ServiceError.invalidInput("The server is gone."))
        let model = makeModel()
        let running = try await run(model)

        model.startWhenCreated("dev")
        #expect(model.startsWhenCreated("dev"))
        await model.creationStarted(try await jobs.startJob(.createMachine(request("dev"))))

        try await eventually(timeout: .seconds(3)) { !model.startsWhenCreated("dev") }
        // The interrupted creation goes, and a machine of that name joins stopped.
        try await supervisor.deleteMachine(named: "dev")
        await images.setFailure(nil)
        _ = try await supervisor.createMachine(request("dev"))
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.state == .stopped }
        try await Task.sleep(for: .milliseconds(200))
        #expect(launcher.launched.isEmpty)
        running.cancel()
    }

    // A creation the model never followed, as when its job could not be read: the listing forgets the mark.
    @Test func anInterruptedCreationForgetsTheMark() async throws {
        await images.setFailure(ServiceError.invalidInput("The server is gone."))
        let model = makeModel()
        #expect(await model.load())

        model.startWhenCreated("dev")
        let job = try await jobs.startJob(.createMachine(request("dev")))
        try await eventually(timeout: .seconds(3)) { try await jobs.job(job.id, waiting: .zero).state.isFinal }
        try await model.reloadListing()

        #expect(item(model, "dev")?.canResume == true)
        #expect(!model.startsWhenCreated("dev"))
    }

    @Test func aCreationThatGoesIsForgotten() async throws {
        let model = makeModel()
        let running = try await run(model)
        await images.holdRequests()

        model.startWhenCreated("dev")
        await model.creationStarted(try await jobs.startJob(.createMachine(request("dev"))))
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.canCancel == true }
        await model.cancel(try #require(item(model, "dev")))
        await images.release()
        try await eventually(timeout: .seconds(3)) { item(model, "dev") == nil }

        #expect(!model.startsWhenCreated("dev"))
        _ = try await machine("dev")
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.state == .stopped }
        try await Task.sleep(for: .milliseconds(100))
        #expect(launcher.launched.isEmpty, "another client's machine of that name stays stopped")
        running.cancel()
    }

    @Test func aMachineThePersonStartedFirstIsLeftToThem() async throws {
        let model = makeModel()
        model.startWhenCreated("dev")
        let dev = try await machine("dev")
        try await runMachine(dev)

        #expect(await model.load())
        #expect(!model.startsWhenCreated("dev"))

        try await supervisor.report(.stopped, detail: nil, for: dev.id)
        launcher.exit(7)
        try await model.reloadListing()
        try await Task.sleep(for: .milliseconds(100))
        #expect(launcher.launched == [dev.id], "only the person's start")
    }

    // The library's own start: a refusal is its `.start` failure with the explanation's actions.
    @Test func aRefusedStartIsTheLibrarysStartFailure() async throws {
        let model = makeModel()
        model.startWhenCreated("dev")
        _ = try await machine("dev")
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 1 << 20, free: 1 << 20))

        #expect(await model.load())

        try await eventually(timeout: .seconds(3)) { model.failure != nil }
        #expect(model.failure?.action == .start && model.failure?.machine == "dev")
        #expect(launcher.launched.isEmpty && !model.startsWhenCreated("dev"))
    }

    // A network that does not start fails the machine with Start Without Network in its detail (ADR-0078, ADR-0104),
    // and the first machine is not started again.
    @Test func aStartThatFailsOnTheNetworkOffersStartWithoutNetwork() async throws {
        let model = makeModel()
        let running = try await run(model)
        launcher.nextWorker = 8

        model.startWhenCreated("dev")
        await model.creationStarted(try await jobs.startJob(.createMachine(request("dev"))))
        try await eventually(timeout: .seconds(3)) { launcher.launched.count == 1 }
        let dev = try #require(item(model, "dev"))
        _ = try await supervisor.checkIn(dev.id, worker: 8, control: control)
        try await supervisor.report(
            .failed, detail: Self.hung.description, startFailure: .network(Self.hung), for: dev.id)
        launcher.exit(8)

        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.failure?.code == "networkUnavailable" }
        #expect(
            item(model, "dev")?.failureActions == [.start(machine: "dev", withoutNetwork: true, queue: false)])
        try await Task.sleep(for: .milliseconds(100))
        #expect(launcher.launched == [dev.id])
        running.cancel()
    }

    @Test func anEmptyLibraryHasNoMachineAndNoCreation() async throws {
        let model = makeModel()
        #expect(await model.load())
        #expect(model.isEmpty)

        await images.holdRequests()
        _ = try await jobs.startJob(.createMachine(request("dev")))
        try await eventually(timeout: .seconds(3)) {
            try await model.reloadListing()
            return !model.isEmpty
        }
        await images.release()
    }
}
