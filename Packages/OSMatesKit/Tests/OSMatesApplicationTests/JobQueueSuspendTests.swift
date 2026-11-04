import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A suspend runs as a job, whose result is the machine suspended with what it saved (ADR-0064).
extension JobQueueTests {
    @Test func suspendsAsAJob() async throws {
        let machine = try await runningMachine()
        let suspension = Suspension(savedAt: .now, hostBuild: nil, bytes: 2 << 30, flushed: true, networkPath: .direct)
        let (store, supervisor) = (store, supervisor)
        control.onSuspend = {
            Task {
                await store.suspend(machine.id, suspension)
                try? await supervisor.report(
                    WorkerReport(.suspended, worker: 7, suspension: suspension), for: machine.id)
            }
            return suspension
        }

        let job = try await jobs.startJob(.suspend(machine: "dev"))
        let finished = try await finished(job)

        #expect(job.kind == .suspend && job.summary == "Suspend dev" && job.machine == "dev")
        guard case .suspended(let status) = finished.result else {
            Issue.record("expected a suspended machine, got \(String(describing: finished.result))")
            return
        }
        #expect(status.state == .suspended && status.suspension == suspension)
    }
}
