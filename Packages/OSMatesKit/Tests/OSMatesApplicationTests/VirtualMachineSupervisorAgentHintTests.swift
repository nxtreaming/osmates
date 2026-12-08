import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// A Linux machine whose agent never answered is told how to install it from its seed (ADR-0090).
extension VirtualMachineSupervisorTests {
    // An answer the worker reports, which osmatesd did not hear as an event, counts as the first.
    @Test func countsAnAnswerItDidNotHearAsTheFirst() async throws {
        let supervisor = makeSupervisor(agentHintDelay: .zero)
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)
        #expect(try await !supervisor.info(of: "dev").agentNeverAnswered)
        try await eventually { try await library.machine(named: "dev").firstAgentAnswer != nil }
    }

    // config.json is written whole, so the record waits for the turn of a setting change under way.
    @Test func recordsAnAnswerItDidNotHearAfterTheChangeUnderWay() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)
        let clock = ManualClock()
        control.clock = clock
        control.settingDelay = .milliseconds(300)
        let web = PortForward(hostPort: 8080, guestPort: 80)
        let change = Task { try await supervisor.change(.forward(web), of: machine.name) }
        try await eventually(every: .milliseconds(5)) { !control.requestedChanges.isEmpty && clock.sleepers == 1 }
        #expect(try await !supervisor.info(of: "dev").agentNeverAnswered)
        #expect(try await library.machine(named: "dev").firstAgentAnswer == nil, "waits for the change's turn")

        clock.advance(by: .milliseconds(300))
        _ = try await change.value
        try await eventually { try await library.machine(named: "dev").firstAgentAnswer != nil }
        #expect(try await library.machine(named: "dev").forwards == [web])
    }

    @Test func tellsHowToInstallTheAgentOnceTheMachineRanWithoutIt() async throws {
        let supervisor = makeSupervisor(agentHintDelay: .seconds(2))
        let machine = try await libraryMachine(supervisor)
        control.reportedAgentStatus = GuestAgentStatus(problem: "The guest agent has not answered.")
        try await run(machine, in: supervisor)
        #expect(try await !supervisor.info(of: "dev").agentNeverAnswered)
        try await eventually(timeout: .seconds(30)) { try await supervisor.info(of: "dev").agentNeverAnswered }

        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: machine.id)
        #expect(try await !supervisor.info(of: "dev").agentNeverAnswered)
        let first = try #require(try await library.machine(named: "dev").firstAgentAnswer)
        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: machine.id)
        #expect(try await library.machine(named: "dev").firstAgentAnswer == first, "kept from the first answer")
    }

    @Test func aWaitThatEndedWithoutTheAgentNamesTheCommandForLinuxOnly() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        #expect(
            await supervisor.agentWaitEnded(machine.id, .guestAgentUnavailable("dev is stopped."))
                == .guestAgentUnavailable("dev is stopped."), "a machine that is not running keeps the error")
        control.reportedAgentStatus = GuestAgentStatus(problem: "The guest agent has not answered.")
        try await run(machine, in: supervisor)
        let error = await supervisor.agentWaitEnded(machine.id, .guestAgentUnavailable("Nothing answered."))
        #expect(error == .guestAgentNeverAnswered(machine: "dev", system: .linux, imported: false))
        #expect(error.description.hasSuffix(CloudInitSeed.manualInstallCommand))
        #expect(try await supervisor.info(of: "dev").agentNeverAnswered)

        let spec = Fixtures.spec(name: "uefi-ids")
        _ = try await supervisor.start(spec)
        #expect(await supervisor.agentWaitEnded(spec.id, .guestAgentUnavailable("x")) == .guestAgentUnavailable("x"))
    }
}
