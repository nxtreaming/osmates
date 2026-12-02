import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// What the window's menus and sheets read of its model: osmatesd's record once the run ended, the quit's remembered
// choice, the snapshot names and Network Activity (ADR-0048, ADR-0086, ADR-0091).
extension MachineWindowModelTests {
    // A window kept after the stop shows what a change from its own menus and from elsewhere recorded.
    @Test func aStoppedWindowFollowsItsSettings() async throws {
        let (model, machine, run) = try await running()
        try await stop(model, machine, run)
        let waiting = Task { try await model.waitUntilReplaced() }
        defer { waiting.cancel() }
        #expect(model.shortcuts == .mac)
        #expect(model.egressMode == .open)

        try await model.setShortcuts(.pc)
        #expect(model.shortcuts == .pc, "the answer shows at once")

        _ = try await supervisor.change(.egress(.mode(.blocked)), of: "dev")
        try await eventually(timeout: .seconds(3)) { model.egressMode == .blocked }
        _ = try await supervisor.change(.shortcuts(.mac), of: "dev")
        try await eventually(timeout: .seconds(3)) { model.shortcuts == .mac }
    }

    // osmatesd's reads do not wait for its changes: a read that began before a change from here answered does not undo
    // it when its answer comes later. The read the change's event brings waits, so that it cannot repair the window.
    @Test func anOlderReadDoesNotUndoAChange() async throws {
        let service = ForwardingService(supervisor)
        let (model, machine, run) = try await running(service: service)
        try await stop(model, machine, run)
        service.holdReads(2)
        let waiting = Task { try await model.waitUntilReplaced() }
        defer { waiting.cancel() }
        try await eventually(timeout: .seconds(3)) { service.heldReads == 1 }

        try await model.setShortcuts(.pc)
        #expect(model.shortcuts == .pc)
        service.releaseReads()

        try await eventually(timeout: .seconds(3)) { service.heldReads == 1 && service.calls("info") == 2 }
        #expect(model.shortcuts == .pc, "the older read's answer is dropped")
        service.releaseReads()
    }

    // A read asked while a change is under way could read osmatesd before the change and answer after it: it waits for
    // the change, then reads.
    @Test func aReadDuringAChangeWaitsForIt() async throws {
        let service = ForwardingService(supervisor)
        let (model, machine, run) = try await running(service: service)
        try await stop(model, machine, run)
        let waiting = Task { try await model.waitUntilReplaced() }
        defer { waiting.cancel() }
        try await eventually(timeout: .seconds(3)) { service.calls("info") == 1 && service.calls("events") >= 2 }
        service.holdChanges()
        service.holdReads(1)
        let change = Task { try await model.setShortcuts(.pc) }
        try await eventually(timeout: .seconds(3)) { service.heldChanges == 1 }
        let asked = service.calls("events")
        service.inject([
            VirtualMachineEvent(sequence: .max, machine: model.spec.id, name: "dev", kind: .settingsChanged)
        ])

        try await eventually(timeout: .seconds(3)) { service.calls("events") >= asked + 2 }
        #expect(service.calls("info") == 1, "no read while the change is under way")
        service.releaseChanges()
        try await eventually(timeout: .seconds(3)) { service.heldReads == 1 }
        service.releaseReads()
        try await change.value
        #expect(model.shortcuts == .pc)
        #expect(service.calls("info") == 2)
    }

    // While the machine runs its reports say, whatever osmatesd answered: the worker applies the change and reports it.
    @Test func aRunningWindowFollowsItsReports() async throws {
        let (model, machine, run) = try await running()
        try await model.setShortcuts(.pc)
        #expect(control.appliedChanges == [.shortcuts(.pc)])
        #expect(model.shortcuts == .mac, "the runner has not reported it")
        #expect(model.condition.phase == .running)
        try await stop(model, machine, run)
    }

    // The choice the person asked to keep is kept once the machine ended its way, and not after a failed
    // suspend.
    @Test func aQuitKeepsItsChoiceOnlyOnceTheMachineEnded() async throws {
        let suite = "com.osmates.tests.quit.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let preference = QuitPreference(suite: suite)
        let failing = FakeEngine()
        let (refused, refusedRun) = try await runningToQuit(on: failing)
        try #require(failing.machines.first).suspendFailure = ServiceError.cannotSuspend("quit", reason: "a test")

        await #expect(throws: (any Error).self) { try await refused.quit(.suspend, remembering: preference) }

        #expect(preference.choice == .ask)
        try #require(failing.machines.first).finish(with: .stopped)
        await refusedRun.value

        let engine = FakeEngine()
        let (model, run) = try await runningToQuit(on: engine)
        try await model.quit(.shutDown, remembering: preference)
        await run.value
        #expect(preference.choice == .shutDown)
    }

    // The worker's run can end before the quit that ended it returns: the worker waits for the quit, which keeps the
    // person's choice first.
    @Test func theWorkerWaitsForTheQuitToKeepItsChoice() async throws {
        let suite = "com.osmates.tests.quit.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let preference = QuitPreference(suite: suite)
        let engine = FakeEngine()
        let (model, run) = try await runningToQuit(on: engine)
        let machine = try #require(engine.machines.first)
        machine.holdSuspends()
        let quit = Task { try await model.quit(.suspend, remembering: preference) }
        try await eventually(timeout: .seconds(3)) { machine.suspends.count == 1 }

        let settled = Task {
            await model.quitSettled()
            return preference.choice
        }
        machine.releaseSuspends()
        await run.value

        #expect(await settled.value == .suspend)
        try await quit.value
    }

    @Test func snapshotNamesComeFromOsmatesd() async throws {
        let (model, machine, run) = try await running()
        _ = try await supervisor.createSnapshot(of: "dev", named: "before update", includingMemory: false)

        #expect(await model.snapshotNames() == ["before update"])

        machine.finish(with: .stopped)
        await run.value
    }

    // Allow… adds its rule through osmatesd, and the window follows the run's path.
    @Test func networkActivityAllowsThroughOsmatesd() async throws {
        let (model, machine, run) = try await running()
        let activity = model.networkActivity()
        #expect(!activity.isLimited)
        let rule = try EgressRule(destination: .name(DomainPattern("example.com")))
        let record = EgressRecord.dns(
            "example.com", type: "A", decision: .refused, reason: .noRule, machine: model.spec.id)

        activity.allowing = NetworkActivityModel.Row(record)
        await activity.allow()

        #expect(activity.allowing == nil)
        #expect(try await supervisor.info(of: "dev").egress?.policy.rules.contains(rule) == true)
        machine.finish(with: .stopped)
        await run.value
    }
}
