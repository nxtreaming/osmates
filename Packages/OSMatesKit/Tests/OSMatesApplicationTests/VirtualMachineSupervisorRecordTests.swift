import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// A machine started from a spec file is listed for an hour after it ends, as a job is kept, and its events are found
// by its name after that (ADR-0005, ADR-0035). A delete waits for a stop under way (ADR-0060).
extension VirtualMachineSupervisorTests {
    func ended(_ spec: VirtualMachineSpec, in supervisor: VirtualMachineSupervisor, worker: Int32 = 4242)
        async throws
    {
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: worker, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)
        try await supervisor.report(.stopped, detail: nil, for: spec.id)
    }

    @Test func keepsAMachineFromASpecFileForTheRetentionAfterItEnds() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec(name: "uefi-ids")
        try await ended(spec, in: supervisor)

        #expect(try await supervisor.virtualMachines().map(\.id) == [spec.id])
        #expect(try await supervisor.info(of: "uefi-ids").status.state == .stopped)
        #expect(try await supervisor.info(of: spec.id.description).status.id == spec.id)
        #expect(try await supervisor.library().machines.map(\.status.id) == [spec.id])
    }

    @Test func forgetsAMachineFromASpecFileOnceItsRetentionIsOver() async throws {
        let supervisor = makeSupervisor(recordRetention: .zero)
        let spec = Fixtures.spec(name: "uefi-ids")
        try await ended(spec, in: supervisor)

        #expect(try await supervisor.virtualMachines().isEmpty)
        await #expect(throws: ServiceError.noSuchMachine("uefi-ids")) { try await supervisor.info(of: "uefi-ids") }
        #expect(try await supervisor.library().machines.isEmpty)
    }

    // A worker that rejoins a restarted daemon with its machine ended gives the record its end.
    @Test func forgetsAMachineThatRejoinedEnded() async throws {
        let supervisor = makeSupervisor(recordRetention: .zero)
        let spec = Fixtures.spec(name: "uefi-ids")

        _ = try await supervisor.rejoin(MachineAssignment(spec: spec), state: .stopped, worker: 4242, control: control)

        #expect(try await supervisor.virtualMachines().isEmpty)
        let events = try await supervisor.events(after: nil, of: "uefi-ids", waiting: .zero)
        #expect(events.map(\.kind) == [.state(.stopped, detail: nil)] && events.allSatisfy { $0.machine == spec.id })
    }

    // A library machine without a record is not described by the record of a machine from a spec file with its name.
    @Test func describesALibraryMachineByItsOwnRecordOnly() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        let spec = Fixtures.spec(name: "dev")
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(.failed, detail: "The guest crashed.", for: spec.id)

        let info = try await supervisor.info(of: "dev")

        #expect(info.status.id == machine.id && info.status.state == .stopped && info.status.detail == nil)
        #expect(info.configuration?.id == machine.id)
        #expect(try await supervisor.info(of: spec.id.description).status.id == spec.id)
        let events = try await supervisor.events(after: nil, of: "dev", waiting: .zero)
        #expect(events.allSatisfy { $0.machine == machine.id })
    }

    @Test func keepsAFailedLibraryMachineListedWithItsDetail() async throws {
        let supervisor = makeSupervisor(recordRetention: .zero)
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)

        try await supervisor.report(.failed, detail: "The guest crashed.", for: machine.id)

        let status = try #require(try await supervisor.virtualMachines().first)
        #expect(status.state == .failed && status.detail == "The guest crashed.")
    }

    @Test func neverForgetsAMachineThatRuns() async throws {
        let supervisor = makeSupervisor(recordRetention: .zero)
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)

        #expect(try await supervisor.virtualMachines().map(\.state) == [.running])
        #expect(try await supervisor.info(of: spec.name).status.state == .running)
    }

    @Test func refusesALateReportForAForgottenMachine() async throws {
        let supervisor = makeSupervisor(recordRetention: .zero)
        let spec = Fixtures.spec()
        try await ended(spec, in: supervisor)
        #expect(try await supervisor.virtualMachines().isEmpty)

        await #expect(throws: ServiceError.unknownMachine(spec.id)) {
            try await supervisor.report(.stopped, detail: nil, for: spec.id)
        }
    }

    // A name started again from a spec file names the machine that runs, else the one that ended last.
    @Test func namesTheMachineThatRunsThenTheOneThatEndedLast() async throws {
        let supervisor = makeSupervisor()
        let first = Fixtures.spec(name: "probe")
        let second = Fixtures.spec(name: "probe")
        try await ended(first, in: supervisor)
        _ = try await supervisor.start(second)
        _ = try await supervisor.checkIn(second.id, worker: 4343, control: control)
        try await supervisor.report(.running, detail: nil, for: second.id)

        #expect(try await supervisor.info(of: "probe").status.id == second.id)

        try await supervisor.report(.stopped, detail: nil, for: second.id)
        #expect(try await supervisor.info(of: "probe").status.id == second.id)
        #expect(try await supervisor.info(of: first.id.description).status.id == first.id)
    }

    @Test func findsAForgottenMachinesEventsByItsNameOrIdentifier() async throws {
        let supervisor = makeSupervisor(recordRetention: .zero)
        let spec = Fixtures.spec(name: "uefi-ids")
        try await ended(spec, in: supervisor)
        #expect(try await supervisor.virtualMachines().isEmpty)

        for name in ["uefi-ids", spec.id.description.lowercased()] {
            let events = try await supervisor.events(after: nil, of: name, waiting: .zero)
            #expect(events.allSatisfy { $0.machine == spec.id })
            #expect(
                events.map(\.kind) == [
                    .state(.starting, detail: nil), .state(.running, detail: nil), .state(.stopped, detail: nil),
                ])
        }
        await #expect(throws: ServiceError.noSuchMachine("nothing")) {
            try await supervisor.events(after: nil, of: "nothing", waiting: .zero)
        }
        #expect(try await supervisor.events(after: nil, of: VirtualMachineID().description, waiting: .zero).isEmpty)
    }

    @Test func findsTheEventsOfACreationByItsName() async throws {
        let supervisor = makeSupervisor()
        await images.holdRequests()
        let creation = Task { try await supervisor.createMachine(linuxRequest()) }

        try await eventually {
            (try? await supervisor.events(after: nil, of: "dev", waiting: .zero))?.map(\.kind) == [.creationStarted]
        }

        try await supervisor.deleteMachine(named: "dev")
        _ = try? await creation.value
    }

    // A stop of a machine whose disk goes ends first; it is forced only past ADR-0049's old bound (ADR-0060).
    @Test func deletesAMachineOnceItsStopEnds() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor, worker: 8)
        try await supervisor.stop(machine.id, force: false)

        let deletion = Task { try await supervisor.deleteMachine(named: "dev") }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await store.configurations[machine.id] != nil, "the stop has not ended")

        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        launcher.exit(8)
        try await deletion.value
        #expect(await store.configurations[machine.id] == nil)
        #expect(control.powerOffCount == 0, "a stop that ends is not forced")
    }

    @Test func deletesAMachineWhoseStopOutlastsTheOldBoundOnceItIsForced() async throws {
        let supervisor = makeSupervisor(stopTimeout: .milliseconds(200))
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor, worker: 8)
        try await supervisor.stop(machine.id, force: false)
        let id = machine.id
        // The worker reports the machine stopped and exits, as after any forced stop.
        control.onPowerOff = { [supervisor, launcher] in
            Task {
                try? await supervisor.report(.stopped, detail: "Powered off.", for: id)
                launcher.exit(8)
            }
        }

        try await supervisor.deleteMachine(named: "dev")

        #expect(control.powerOffCount == 1)
        #expect(await store.configurations[machine.id] == nil)
    }

    @Test func stillRefusesToDeleteAMachineThatRuns() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor, worker: 8)

        await #expect(throws: ServiceError.machineRunning("dev")) { try await supervisor.deleteMachine(named: "dev") }
        #expect(control.stopCount == 0 && control.powerOffCount == 0)
    }

    // What a compaction of `dev` is refused with, which the supervisor checks before anything else.
    func compactionRefusal(_ supervisor: VirtualMachineSupervisor) async -> ServiceError? {
        do {
            _ = try await supervisor.compactDisk(named: "dev", job: JobID()) { _ in }
            return nil
        } catch {
            return error as? ServiceError
        }
    }

    // The delete holds the machine from its start, so nothing starts it between the stop's end and the delete.
    @Test func refusesToStartAMachineWhoseDeleteWaitsForItsStop() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor, worker: 8)
        try await supervisor.stop(machine.id, force: false)
        let deletion = Task { try await supervisor.deleteMachine(named: "dev") }
        try await eventually { await compactionRefusal(supervisor) == .machineBeingDeleted("dev") }

        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        await #expect(throws: ServiceError.machineBeingDeleted("dev")) {
            try await supervisor.startMachine(named: "dev")
        }
        launcher.exit(8)
        try await deletion.value

        #expect(await store.configurations[machine.id] == nil)
        #expect(launcher.launched == [machine.id] && control.powerOffCount == 0)
    }

    // A revert's stop is no stop for a delete to wait on.
    @Test func refusesAtOnceToDeleteAMachineWhoseRevertStopsIt() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        _ = try await supervisor.createSnapshot(of: "dev", named: "clean", includingMemory: false)
        try await run(machine, in: supervisor, worker: 8)
        let revert = Task { try await supervisor.revert("dev", to: "clean") }
        try await eventually { control.powerOffCount == 1 }

        await #expect(throws: ServiceError.machineBeingReverted("dev")) {
            try await supervisor.deleteMachine(named: "dev")
        }

        launcher.exit(8)
        #expect(try await revert.value.status.state == .starting)
        #expect(await store.configurations[machine.id] != nil && control.stopCount == 0)
    }

    // A cancelled job's delete stops waiting, and the stop goes on without it.
    @Test func aCancelledDeleteLeavesAMachineThatStops() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor, worker: 8)
        try await supervisor.stop(machine.id, force: false)
        let deletion = Task { try await supervisor.deleteMachine(named: "dev") }
        try await eventually { await compactionRefusal(supervisor) == .machineBeingDeleted("dev") }

        deletion.cancel()

        await #expect(throws: CancellationError.self) { try await deletion.value }
        #expect(try await supervisor.info(of: "dev").status.state == .stopping)
        #expect(await store.configurations[machine.id] != nil && control.powerOffCount == 0)
        #expect(await compactionRefusal(supervisor) == .compactingRunningMachine("dev"))
    }
}
