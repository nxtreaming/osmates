import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

// An owner that ended while osmatesd was away still ends its machine, whichever comes first of the successor's look
// and the worker's rejoin, and a throwaway run's clone goes with the osmatesd that ran it (ADR-0124 point 9).
extension VirtualMachineSupervisorTests {
    // Process 5151 never runs, so its machine's owner is gone when the successor looks.
    static let goneOwner = MachineOwner(processIdentifier: 5151, startedAt: FakeProcessMonitor.defaultStart)

    // An owned clone that a previous osmatesd's worker 8 runs, holding its bundle.
    func ownedClone(
        _ name: String = "owned", owner: MachineOwner, isEphemeral: Bool = true, ownedByRun: Bool = false
    ) async throws -> MachineConfiguration {
        let source = try await library.machine(named: "dev")
        let clone = try await library.clone(
            source, files: nil, snapshot: nil, as: name, isEphemeral: isEphemeral, owner: owner,
            ownedByRun: ownedByRun)
        bundleLock.setHolder(
            WorkerLock(pid: 8, build: nil, machine: clone.id, name: clone.name), at: library.machineLock(of: clone.id))
        return clone
    }

    func rejoin(
        _ clone: MachineConfiguration, in supervisor: VirtualMachineSupervisor, control lease: MachineLease? = nil,
        kept: Bool = false
    ) async throws -> MachineAssignment {
        try await supervisor.rejoin(
            MachineAssignment(spec: try await library.startSpec(for: clone), control: lease, keptForThePerson: kept),
            state: .running, worker: 8, control: control)
    }

    // The worker reports the stop, or the forced stop of a run's clone, lets go of the bundle and exits, as one does.
    // As a worker does: it reports the machine stopped, then exits, which the supervisor hears at once.
    func stopsAndExits(_ clone: MachineConfiguration, in supervisor: VirtualMachineSupervisor) async throws {
        try await eventually { control.stopCount + control.powerOffCount > 0 }
        bundleLock.setHolder(Int32?.none, at: library.machineLock(of: clone.id))
        try await supervisor.report(.stopped, detail: nil, for: clone.id)
        launcher.exit(8)
    }

    @Test(arguments: [true, false]) func stopsAnOwnedMachineWhoseOwnerEndedWhileOsmatesdWasAway(resumeFirst: Bool)
        async throws
    {
        _ = try await libraryMachine(makeSupervisor())
        let clone = try await ownedClone(owner: Self.goneOwner)
        let successor = makeSupervisor()

        if resumeFirst {
            await successor.resume()
            try await Task.sleep(for: .milliseconds(100))
            #expect(await store.configurations[clone.id] != nil, "its worker holds it")
            _ = try await rejoin(clone, in: successor)
        } else {
            _ = try await rejoin(clone, in: successor)
            await successor.resume()
        }
        try await stopsAndExits(clone, in: successor)

        try await eventually { await store.configurations[clone.id] == nil }
        #expect(control.stopCount == 1)
    }

    // A machine that is not ephemeral is asked to stop, once, when its owner ends after the rejoin.
    @Test func asksAnOwnedMachineToStopOnce() async throws {
        _ = try await libraryMachine(makeSupervisor())
        let owner = try #require(processes.owner(4242))
        let machine = try await ownedClone("kept", owner: owner, isEphemeral: false)
        let successor = makeSupervisor()
        await successor.resume()
        _ = try await rejoin(machine, in: successor)
        try await Task.sleep(for: .milliseconds(50))
        #expect(control.stopCount == 0)

        processes.exit(4242)

        try await eventually { control.stopCount == 1 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(control.stopCount == 1)
        #expect(await store.configurations[machine.id] != nil)
    }

    // One that is not ephemeral, whose owner ended while osmatesd was away, is asked to stop once its worker rejoins,
    // and stays.
    @Test func asksAnOwnedMachineWhoseOwnerEndedWhileOsmatesdWasAwayToStopOnce() async throws {
        _ = try await libraryMachine(makeSupervisor())
        let machine = try await ownedClone("kept", owner: Self.goneOwner, isEphemeral: false)
        let successor = makeSupervisor()
        await successor.resume()
        try await Task.sleep(for: .milliseconds(50))
        #expect(control.stopCount == 0)

        _ = try await rejoin(machine, in: successor)

        try await eventually { control.stopCount == 1 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(control.stopCount == 1)
        #expect(await store.configurations[machine.id] != nil)
    }

    // A worker of another build does not rejoin; it is asked to shut down once, whether it shows itself before or
    // after the successor's look, and its ephemeral machine goes once it lets go of it.
    @Test(arguments: [true, false]) func endsAnOwnedMachineAWorkerOfAnotherBuildHolds(resumeFirst: Bool) async throws {
        _ = try await libraryMachine(makeSupervisor())
        let clone = try await ownedClone(owner: Self.goneOwner)
        let lock = library.machineLock(of: clone.id)
        bundleLock.setHolder(
            WorkerLock(pid: 900, build: "0.1.0 (cccc3333)", machine: clone.id, name: clone.name), at: lock)
        let successor = makeSupervisor()
        let foreign = OwnerForeignControl()

        if resumeFirst {
            await successor.resume()
            try await Task.sleep(for: .milliseconds(100))
            await successor.announce(Self.foreign(clone), control: foreign)
            await successor.announce(Self.foreign(clone), control: foreign)
        } else {
            await successor.announce(Self.foreign(clone), control: foreign)
            await successor.resume()
        }

        try await eventually { foreign.received == [.shutDown] }
        bundleLock.setHolder(Int32?.none, at: lock)
        await successor.announce(Self.foreign(clone, state: .stopped), control: foreign)
        _ = try await successor.virtualMachines()
        try await eventually { await store.configurations[clone.id] == nil }
        #expect(foreign.received == [.shutDown])
    }

    // Its run ended with the osmatesd that ran it.
    @Test func endsARunsCloneLeftByItsOsmatesd() async throws {
        _ = try await libraryMachine(makeSupervisor())
        let clone = try await ownedClone("dev-run", owner: Self.goneOwner, ownedByRun: true)
        let successor = makeSupervisor()
        await successor.resume()
        try await Task.sleep(for: .milliseconds(50))

        _ = try await rejoin(clone, in: successor)
        try await stopsAndExits(clone, in: successor)

        try await eventually { await store.configurations[clone.id] == nil }
        #expect(control.powerOffCount == 1 && control.stopCount == 0)
    }

    // The person kept it from their own session's agent, which is gone too: it stays until nobody sees it.
    @Test func keepsARunsCloneThePersonKeptAcrossARestart() async throws {
        _ = try await libraryMachine(makeSupervisor())
        let clone = try await ownedClone("dev-run", owner: Self.goneOwner, ownedByRun: true)
        let successor = makeSupervisor()
        await successor.resume()

        let assignment = try await rejoin(clone, in: successor, control: Self.pausedLease(of: clone), kept: true)
        try await Task.sleep(for: .milliseconds(100))

        #expect(assignment.keptForThePerson)
        #expect(control.powerOffCount == 0)
        try await successor.record(.keptCloneUnseen, for: clone.id)
        #expect(control.powerOffCount == 1)
    }

    // The person held it when its osmatesd ended, before the run could keep it; the worker hears it is kept with
    // their hold, and says when nobody sees it.
    @Test func keepsARunsCloneThePersonHeldWhenItsOsmatesdEnded() async throws {
        _ = try await libraryMachine(makeSupervisor())
        let clone = try await ownedClone("dev-run", owner: Self.goneOwner, ownedByRun: true)
        processes.run(Self.agent.processIdentifier)
        let successor = makeSupervisor()
        await successor.resume()

        let assignment = try await rejoin(clone, in: successor, control: Self.pausedLease(of: clone))
        try await Task.sleep(for: .milliseconds(100))

        #expect(assignment.control?.isPaused == true)
        #expect(assignment.keptForThePerson)
        #expect(control.powerOffCount == 0)
        try await successor.record(.keptCloneUnseen, for: clone.id)
        #expect(control.powerOffCount == 1)
    }

    // A hold whose agent's process went too is not adopted, so the worker would never hear the clone is kept: it goes
    // with its run.
    @Test func endsARunsCloneWhoseHoldWentWithItsAgent() async throws {
        _ = try await libraryMachine(makeSupervisor())
        let clone = try await ownedClone("dev-run", owner: Self.goneOwner, ownedByRun: true)
        let successor = makeSupervisor()
        await successor.resume()

        let assignment = try await rejoin(clone, in: successor, control: Self.pausedLease(of: clone))
        try await stopsAndExits(clone, in: successor)

        #expect(assignment.control == nil)
        #expect(!assignment.keptForThePerson)
        try await eventually { await store.configurations[clone.id] == nil }
        #expect(control.powerOffCount == 1)
    }

    // A session-bound clone stops when its session ends, held or not, as before (ADR-0033 point 6).
    @Test func stopsASessionBoundCloneAsBefore() async throws {
        let supervisor = makeSupervisor()
        _ = try await libraryMachine(supervisor)
        let clone = try await supervisor.clone(
            CloneRequest(source: "dev", name: "bound", isEphemeral: true, ownerProcess: 4242))
        try await run(clone, in: supervisor, worker: 8)
        let session = try #require(processes.owner(4242))
        _ = try await supervisor.takeControl(
            of: clone.id, for: LeaseHolder(session: .process(session), clientKey: "c", name: "c", displayName: "c"),
            takingSnapshot: false)
        try await supervisor.record(.personTookControl, for: clone.id)
        #expect(try await supervisor.info(of: "bound").control?.isPaused == true)

        processes.exit(4242)

        try await eventually { control.stopCount == 1 }
    }

    static let agent = MachineOwner(processIdentifier: 6161, startedAt: FakeProcessMonitor.defaultStart)

    static func pausedLease(of clone: MachineConfiguration) -> MachineLease {
        var lease = MachineLease(
            machine: clone.id,
            holder: LeaseHolder(session: .process(agent), clientKey: "c", name: "c", displayName: "c"),
            acquiredAt: .now)
        lease.pausedSince = .now
        return lease
    }

    static func foreign(_ machine: MachineConfiguration, state: VirtualMachineState = .running) -> ForeignWorker {
        ForeignWorker(
            machine: machine.id, name: machine.name, pid: 900, version: "0.1.0", signature: "cccc3333",
            engineRevision: "e1", state: state, engine: false, memory: machine.memorySize, refusal: nil)
    }
}

final class OwnerForeignControl: ForeignControl {
    private let ends = Mutex<[QuitWay]>([])

    var received: [QuitWay] { ends.withLock { $0 } }

    func end(_ way: QuitWay) async throws {
        ends.withLock { $0.append(way) }
    }
}
