import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// Saved memory the machine does not take leaves it as it was: the worker reports it stopped, for osmatesd to start the
// reverted disk in a machine of the configuration's shape; a failure after the memory loaded fails the start
// (ADR-0079).
extension VirtualMachineRunnerTests {
    @Test func stopsWithoutBootingWhenSavedMemoryDoesNotLoad() async throws {
        var spec = spec
        spec.savedState = .snapshot(URL(filePath: "/tmp/snapshot", directoryHint: .isDirectory))
        spec.savedNetworkPath = .direct
        engine.restoreFailure = MachineRestoreFailure.notRestored("the configuration differs")
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)

        await runner.run(MachineAssignment(spec: spec))

        #expect(coordinator.reportedStates == [.stopped])
        #expect(coordinator.workerReports.last?.restoreFailure?.contains("the configuration differs") == true)
        let machine = try #require(engine.machines.first)
        let isRunning = await machine.isRunning
        #expect(machine.restoredFrom == nil && !isRunning)
    }

    @Test func failsWhenResumeFailsAfterARestore() async throws {
        var spec = spec
        spec.savedState = .snapshot(URL(filePath: "/tmp/snapshot", directoryHint: .isDirectory))
        spec.savedNetworkPath = .direct
        engine.restoreFailure = TestFailure()
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator)

        await runner.run(MachineAssignment(spec: spec))

        #expect(coordinator.reportedStates == [.failed])
    }
}
