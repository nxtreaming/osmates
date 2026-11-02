import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// `vm start --wait agent` on a Linux machine whose agent never answered ends with how to install it (ADR-0090).
extension JobQueueTests {
    @Test func aStartsWaitForAnAgentThatNeverAnsweredGivesTheInstallCommand() async throws {
        let machine = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let jobs = JobQueue(service: supervisor, output: output, host: host, startTimeout: .milliseconds(300))
        control.agentSilence = GuestSilence(
            agentSilentFor: .seconds(400), quietFor: .seconds(400), answeredSinceStart: false)
        control.reportedAgentStatus = GuestAgentStatus(problem: "The guest agent has not answered.")
        let job = try await jobs.startJob(.startMachine(name: "dev", readiness: .agent, options: StartOptions()))
        while launcher.launched.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        let status = try await finished(job, in: jobs)

        #expect(status.state == .failed)
        #expect(
            status.failure?.description
                == ServiceError.guestAgentNeverAnswered(machine: "dev", system: .linux, imported: false).description)
        #expect(try await supervisor.info(of: "dev").agentNeverAnswered)
    }
}
