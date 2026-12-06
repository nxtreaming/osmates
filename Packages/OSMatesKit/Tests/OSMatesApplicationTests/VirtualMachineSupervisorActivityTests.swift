import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// osmatesd asks a running machine's worker how busy it is, and no other's (ADR-0076).
extension VirtualMachineSupervisorTests {
    static let activity = MachineActivity(
        elapsed: .milliseconds(5_000), guestCPUs: 2, guestBusy: 0.03, macCPU: 0.12, watts: nil)

    @Test func showsTheActivityOfARunningMachine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)
        control.activityResult = Self.activity

        #expect(try await supervisor.info(of: machine.name).activity == Self.activity)
        #expect(control.activityCalls == 1)
    }

    @Test func showsNoActivityOfAStoppedOrPausedMachine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        control.activityResult = Self.activity
        #expect(try await supervisor.info(of: machine.name).activity == nil)

        try await run(machine, in: supervisor)
        try await supervisor.report(.paused, detail: Self.fullVolume, for: machine.id)
        #expect(try await supervisor.info(of: machine.name).activity == nil)
        #expect(control.activityCalls == 0)
    }

    // A worker that does not tell its activity leaves it out of the machine's info, past a quick answer's bound.
    @Test func showsTheRestOfTheInfoWhenTheWorkerDoesNotTellItsActivity() async throws {
        let supervisor = answeringSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)
        control.activityResult = Self.activity
        control.hang("activity")
        let answers = Task {
            defer { control.answer("activity") }
            try await Task.sleep(for: .seconds(10))
        }
        defer { answers.cancel() }

        let started = ContinuousClock.now
        let info = try await supervisor.info(of: machine.name)
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(info.activity == nil)
        #expect(info.status.state == .running && info.shares != nil && info.agent != nil)
    }
}
