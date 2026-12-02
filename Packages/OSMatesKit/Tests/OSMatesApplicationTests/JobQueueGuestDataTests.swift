import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// A job's failure and progress keep the guest's words a piece apart, so `osmates mcp` marks them across XPC (ADR-0102).
extension JobQueueTests {
    @Test func aJobsFailureKeepsTheAgentsWordsApart() async throws {
        _ = try await runningMachine()
        control.guest.refuseToStart("hostile", because: HostileGuest.hostile)

        let job = try await jobs.startJob(
            .execute(machine: "dev", process: GuestProcessRequest(["hostile"]), input: nil))
        let status = try await finished(job)

        #expect(status.state == .failed)
        let failure = try #require(status.failure)
        let guests = failure.text.pieces.filter { if case .guest = $0 { true } else { false } }
        #expect(guests.count == 1 && failure.text.quotesGuest, "\(failure.text)")
        #expect(!failure.description.unicodeScalars.contains { $0 == "\u{1B}" || GuestText.isHidden($0) })
        #expect(try JSONDecoder().decode(ServiceFailure.self, from: JSONEncoder().encode(failure)) == failure)
    }

    @Test func aSilentAgentsLastErrorIsAGuestPiece() async throws {
        _ = try await runningMachine()
        control.guest.endless = ["count"]
        let job = try await jobs.startJob(.execute(machine: "dev", process: GuestProcessRequest(["count"]), input: nil))
        try await eventually { control.guest.startedProcesses.count == 1 }

        control.agentSilence = GuestSilence(
            agentSilentFor: .seconds(41), quietFor: .seconds(41), answeredSinceStart: true,
            problem: HostileGuest.hostile)
        try await eventually {
            try await jobs.job(job.id, waiting: .zero).progress?.message.quotesGuest == true
        }
        let message = try #require(try await jobs.job(job.id, waiting: .zero).progress?.message)
        #expect(message.pieces.contains(.guest(HostileGuest.hostile)))
        #expect(
            message.pieces.first
                == .host(
                    "Waiting for the guest agent of dev: The guest agent has not answered for 41 seconds. The last connection to the agent failed: "
                ))
        control.agentSilence = nil
        _ = try await jobs.cancelJob(job.id)
    }

    // A worker that refuses to turn the run's clone off, with the guest's words: it is terminated, the clone goes and
    // the words show nowhere.
    @Test func aRefusedPowerOffEndsTheWorkerAndKeepsTheAgentsWordsOut() async throws {
        let source = try await supervisor.createMachine(
            MachineRequest(name: "base", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        control.onPowerOff = { throw ServiceError.guestRequestFailed(HostileGuest.hostile) }
        defer { control.onPowerOff = {} }

        let job = try await jobs.startJob(.run(RunRequest(source: "base", process: GuestProcessRequest(["true"]))))
        var clone: VirtualMachineID?
        for _ in 0..<500 {
            clone = launcher.launched.first { $0 != source.id }
            if clone != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let id = try #require(clone)
        _ = try await supervisor.checkIn(id, worker: 21, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        let status = try await finished(job)

        #expect(status.state == .succeeded, "\(status)")
        #expect(status.steps?.last?.step == .delete && status.steps?.last?.problem == nil, "\(status)")
        #expect(launcher.forceTerminated == [21])
        #expect(await store.configurations[id] == nil)
        let words = (status.progress?.message.pieces ?? []) + (status.failure?.text.pieces ?? [])
        #expect(!words.contains { "\($0)".contains("OSMCANARY") }, "\(words)")
    }
}
