import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0233: osmatesd starts a creation's machine once it is made; the library selects it and brings its window forward
// as for a start from here. A template's clone, made at once, starts from here.
extension LibraryModelTests {
    func startingRequest(_ name: String, opensWindow: Bool = true) -> MachineRequest {
        var request = request(name, display: DisplaySpec(width: 1280, height: 800))
        request.start = CreationStart(opensWindow: opensWindow)
        return request
    }

    // Listed as a creation first, as a download that takes a while is.
    func createListed(_ request: MachineRequest, in model: LibraryModel) async throws {
        await images.holdRequests()
        await model.creationStarted(try await jobs.startJob(.createMachine(request)))
        try await eventually(timeout: .seconds(3)) { item(model, request.name)?.isCreation == true }
        await images.release()
    }

    @Test func aMachineOsmatesdStartsOnceMadeComesForward() async throws {
        let model = makeModel()
        let running = try await run(model)
        activation.isActive = true

        try await createListed(startingRequest("desk"), in: model)

        try await eventually(timeout: .seconds(3)) { launcher.launched.count == 1 }
        let desk = try #require(item(model, "desk"))
        #expect(launcher.launched == [desk.id])
        _ = try await supervisor.checkIn(desk.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: desk.id)
        let request = LibraryModel.WindowRequest(machine: desk.id, worker: 7)
        try await eventually(timeout: .seconds(3)) { activation.broughtForward == [request] }
        #expect(model.selection == desk.id)
        try await model.reloadListing()
        try await Task.sleep(for: .milliseconds(100))
        #expect(launcher.launched == [desk.id] && activation.broughtForward == [request], "started and shown once")
        running.cancel()
    }

    @Test func aMachineStartedWithItsWindowClosedStaysBehind() async throws {
        let model = makeModel()
        let running = try await run(model)
        activation.isActive = true

        try await createListed(startingRequest("desk", opensWindow: false), in: model)

        try await eventually(timeout: .seconds(3)) { launcher.launched.count == 1 }
        let desk = try #require(item(model, "desk"))
        _ = try await supervisor.checkIn(desk.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: desk.id)
        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.state == .running }
        try await Task.sleep(for: .milliseconds(100))
        #expect(activation.broughtForward.isEmpty && control.windowShows == 0)
        running.cancel()
    }

    // ADR-0236: a welcome machine's window waits behind the welcome's page; one still creating at the welcome's end
    // comes forward once it runs.
    @Test func aWelcomeMachineStillCreatingAtItsEndComesForwardOnceItRuns() async throws {
        let model = makeModel()
        let running = try await run(model)
        activation.isActive = true
        model.holdWindowUntilTheWelcomeEnds("desk")
        await images.holdRequests()
        await model.creationStarted(try await jobs.startJob(.createMachine(startingRequest("desk"))))
        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.isCreation == true }

        await model.welcomeEnded()
        await images.release()

        try await eventually(timeout: .seconds(3)) { launcher.launched.count == 1 }
        let desk = try #require(item(model, "desk"))
        _ = try await supervisor.checkIn(desk.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: desk.id)
        try await eventually(timeout: .seconds(3)) {
            activation.broughtForward == [LibraryModel.WindowRequest(machine: desk.id, worker: 7)]
        }
        running.cancel()
    }

    // A network that does not start fails the machine with Start Without Network in its detail (ADR-0078, ADR-0104).
    @Test func aStartThatFailsOnTheNetworkOffersStartWithoutNetwork() async throws {
        let model = makeModel()
        let running = try await run(model)
        launcher.nextWorker = 8

        await model.creationStarted(try await jobs.startJob(.createMachine(startingRequest("dev"))))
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

    @Test func aTemplatesCloneStartsFromHereWhenAsked() async throws {
        let dev = try await machine("dev")
        let web = try await machine("web")
        let model = makeModel()
        #expect(await model.load())

        await model.madeFromTemplate(MachineDetails(web))
        #expect(launcher.launched.isEmpty && model.selection == web.id)
        await model.madeFromTemplate(MachineDetails(dev), starts: true)

        #expect(launcher.launched == [dev.id] && model.selection == dev.id)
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
