import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// ADR-0232: osmatesd starts a creation's machine once it joins the library, from the creation's record, so a restart of
// osmatesd keeps it; a start it cannot make is an event with why.
extension VirtualMachineSupervisorTests {
    func startingRequest(_ name: String = "dev", opensWindow: Bool = true) -> MachineRequest {
        var request = linuxRequest(name, display: DisplaySpec(width: 1280, height: 800))
        request.start = CreationStart(opensWindow: opensWindow)
        return request
    }

    func status(of id: VirtualMachineID, in supervisor: VirtualMachineSupervisor) async throws
        -> VirtualMachineStatus?
    {
        try await supervisor.virtualMachines().first { $0.id == id }
    }

    @Test func startsTheMachineOnceItJoinsTheLibrary() async throws {
        let supervisor = makeSupervisor()

        let machine = try await supervisor.createMachine(startingRequest(opensWindow: false))

        #expect(launcher.launched == [machine.id])
        #expect(try await status(of: machine.id, in: supervisor)?.state == .starting)
        let assignment = try await supervisor.checkIn(
            machine.id, worker: FakeWorkerLauncher.firstWorker, control: control)
        #expect(!assignment.opensWindow)
        let kinds = try await supervisor.events(after: nil, of: "dev", waiting: .zero).map(\.kind)
        #expect(kinds.contains(.created) && !kinds.contains { $0.encodedCase == .notStartedWhenReady })
        let report = await CreationStartReport.read(machine.id, in: supervisor)
        #expect(report?.sentence(showing: "vm_info").description == "It is starting; vm_info shows when it runs.")
    }

    @Test func leavesTheMachineStoppedWithoutTheStart() async throws {
        let supervisor = makeSupervisor()

        let machine = try await supervisor.createMachine(linuxRequest())

        #expect(launcher.launched.isEmpty)
        #expect(try await status(of: machine.id, in: supervisor)?.state == .stopped)
        #expect(await CreationStartReport.read(machine.id, in: supervisor) == nil, "its client says how to start it")
    }

    // A download an earlier osmatesd left goes on in the next, and its machine starts as the first was asked.
    @Test func aRestartedOsmatesdStartsTheMachineOfTheCreationItGoesOnWith() async throws {
        await store.record(MachineCreation(request: startingRequest("download")))
        let supervisor = makeSupervisor()
        await supervisor.resume()
        #expect(await supervisor.resumableCreations() == ["download"])

        let machine = try await supervisor.resumeCreation(named: "download")

        #expect(launcher.launched == [machine.id])
        let assignment = try await supervisor.checkIn(
            machine.id, worker: FakeWorkerLauncher.firstWorker, control: control)
        #expect(assignment.opensWindow)
    }

    // Another process holds the new machine's bundle, as a worker of another build would.
    @Test func aStartItCannotMakeIsAnEventWithWhy() async throws {
        let supervisor = makeSupervisor()
        await images.holdRequests()
        let creation = Task { try await supervisor.createMachine(startingRequest()) }
        try await eventually { try await state(of: "dev", in: supervisor) != nil }
        let id = try #require(try await supervisor.creations().first?.id)
        bundleLock.setHolder(4242, at: library.machineLock(of: id))
        await images.release()

        let machine = try await creation.value

        #expect(launcher.launched.isEmpty)
        #expect(try await status(of: machine.id, in: supervisor)?.state == .stopped)
        let refusals = try await supervisor.events(after: nil, of: "dev", waiting: .zero).compactMap { event in
            if case .notStartedWhenReady(let explanation) = event.kind { explanation } else { nil }
        }
        #expect(refusals.map(\.code) == [ServiceError.EncodedCase.machineInUse.rawValue])
        let report = await CreationStartReport.read(machine.id, in: supervisor)
        #expect(report == refusals.first.map(CreationStartReport.notStarted))
        #expect(report?.sentence(showing: "vm_info").description.hasPrefix("It didn’t start: ") == true)
    }
}
