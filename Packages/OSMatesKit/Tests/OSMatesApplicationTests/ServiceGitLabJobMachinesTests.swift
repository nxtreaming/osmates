import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// osmatesd deletes a stopped throwaway clone itself once its worker exits, so a job's own delete meets that one.
extension VirtualMachineSupervisorTests {
    func stoppedThrowawayClone(_ supervisor: VirtualMachineSupervisor) async throws -> MachineConfiguration {
        _ = try await libraryMachine(supervisor)
        let clone = try await supervisor.clone(CloneRequest(source: "dev", name: "scratch", isEphemeral: true))
        try await run(clone, in: supervisor, worker: 8)
        try await supervisor.report(.stopped, detail: nil, for: clone.id)
        try await Task.sleep(for: .milliseconds(300))
        return clone
    }

    @Test func aJobsDeleteOfACloneOsmatesdIsDeletingEndsOnceItIsGone() async throws {
        let supervisor = makeSupervisor()
        let clone = try await stoppedThrowawayClone(supervisor)
        await #expect(throws: ServiceError.machineBeingDeleted("scratch")) {
            try await supervisor.deleteMachine(named: "scratch")
        }
        let machines = ServiceGitLabJobMachines(service: supervisor, jobs: FakeJobList(), stopBound: .seconds(30))

        let deletion = Task { try await machines.delete("scratch") }
        try await Task.sleep(for: .milliseconds(700))
        launcher.exit(8)

        #expect(try await deletion.value)
        #expect(await store.configurations[clone.id] == nil)
    }

    @Test func aJobsDeleteSaysWhenACloneOsmatesdIsDeletingStays() async throws {
        let supervisor = makeSupervisor(workerExit: .seconds(30))
        let clone = try await stoppedThrowawayClone(supervisor)
        let machines = ServiceGitLabJobMachines(service: supervisor, jobs: FakeJobList(), stopBound: .seconds(2))

        let stayed = ServiceError.controlFailed(
            "scratch was still in the library 2 seconds after osmatesd began deleting it.")
        await #expect(throws: stayed) { try await machines.delete("scratch") }

        launcher.exit(8)
        try await eventually { await store.configurations[clone.id] == nil }
    }
}
