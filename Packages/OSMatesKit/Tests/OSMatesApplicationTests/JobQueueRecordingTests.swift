import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// A recorded job's output and end reach the recorder with its job and the ticket of the call that started it
// (ADR-0101 point 7).
extension JobQueueTests {
    @Test func handsARecordedJobsOutputAndEndWithItsJobAndTicket() async throws {
        _ = try await runningMachine()
        let recording = FakeSessionRecording()
        let jobs = JobQueue(
            service: supervisor, output: output, host: host, startTimeout: .seconds(5), recording: recording)
        let ticket = AuditTicket(7, seq: 70)
        let job = try await AuditContext.$ticket.withValue(ticket) {
            try await jobs.startJob(
                .execute(machine: "dev", process: GuestProcessRequest(["echo", "hello", "jobs"]), input: nil),
                media: nil)
        }
        _ = try await finished(job, in: jobs)
        try await eventually {
            recording.entries.contains { if case .jobEnded = $0 { true } else { false } }
        }
        let outputs = recording.entries.compactMap { entry -> (AuditTicket, JobID, Data)? in
            if case .output(let ticket, let id, .standardOutput, let data) = entry { (ticket, id, data) } else { nil }
        }
        #expect(outputs.allSatisfy { $0.0 == ticket && $0.1 == job.id })
        #expect(outputs.reduce(Data()) { $0 + $1.2 } == Data("hello jobs".utf8))
        guard case .jobEnded(ticket, let status)? = recording.entries.last else {
            Issue.record("\(recording.entries)")
            return
        }
        #expect(status.id == job.id && status.state == .succeeded)

        // A job no call started, as the person's, reaches no recorder.
        let count = recording.entries.count
        _ = try await finished(
            try await jobs.startJob(
                .execute(machine: "dev", process: GuestProcessRequest(["echo", "x"]), input: nil), media: nil),
            in: jobs)
        #expect(recording.entries.count == count)
    }
}
