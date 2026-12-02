import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// A first logon step that fails holds Setup's shutdown back, and the creation fails with the step the record names,
// which the agent reads once it answers (ADR-0072).
extension VirtualMachineSupervisorTests {
    func firstLogonRecord(holding lines: [String]) {
        control.guest.responder = { command in
            guard command.arguments == WindowsFirstLogon.readsTheRecord.arguments else {
                return GuestCommandResult(exitCode: 0)
            }
            return GuestCommandResult(exitCode: 0, standardOutput: Data(lines.map { "\($0)\r\n" }.joined().utf8))
        }
    }

    func recordReads() -> Int {
        control.guest.commands.count { $0.arguments == WindowsFirstLogon.readsTheRecord.arguments }
    }

    static func failedFirstLogon(_ task: String) -> String {
        "Windows' first logon could not \(task), so Setup did not finish."
    }

    @Test func aFailedFirstLogonStepFailsTheCreationWithItsName() async throws {
        let supervisor = makeSupervisor()
        exitsOnPowerOff()
        let (creation, id) = try await installingWindows(supervisor)
        firstLogonRecord(holding: ["ECHO is on.", "viofs", "shares-service"])

        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: id)

        try await expectInstallationFailed(
            creation, id: id, name: "win", reason: Self.failedFirstLogon("install viofs, the shared folders' driver"),
            in: supervisor)
        #expect(control.powerOffCount == 1, "the worker ends the machine the first logon left on")
    }

    // The agent comes in the middle of the first logon, so a step after it fails after the first read.
    @Test func aStepThatFailsAfterTheAgentAnsweredFailsTheCreationAtALaterRead() async throws {
        let supervisor = makeSupervisor()
        exitsOnPowerOff()
        let (creation, id) = try await installingWindows(supervisor)
        firstLogonRecord(holding: [])

        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: id)
        try await eventually(every: .milliseconds(5)) { recordReads() >= 2 }
        #expect(try await state(of: "win", in: supervisor) == .inProgress(step: .installingWindows, job: nil))
        firstLogonRecord(holding: ["keyboards"])

        try await expectInstallationFailed(
            creation, id: id, name: "win", reason: Self.failedFirstLogon("set the account's keyboards"),
            in: supervisor)
    }

    // An empty record, and the guest's own shutdown makes the machine; another answer of the agent reads nothing twice
    // at once, the reads end with the machine, and the machine's own starts read none.
    @Test func aFirstLogonWhoseStepsPassedEndsWithSetupsShutdown() async throws {
        let supervisor = makeSupervisor()
        let (creation, id) = try await installingWindows(supervisor)
        firstLogonRecord(holding: [])

        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: id)
        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: id)
        try await eventually(every: .milliseconds(5)) { recordReads() >= 3 }
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(9)

        let machine = try await creation.value
        #expect(await store.configurations[id] == machine)
        let reads = recordReads()
        try await Task.sleep(for: .milliseconds(300))
        #expect(recordReads() == reads, "no read after the machine stopped")
        #expect(control.powerOffCount == 0 && control.stopCount == 0, "the guest turned itself off")

        try await run(machine, in: supervisor)
        try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: machine.id)
        try await Task.sleep(for: .milliseconds(300))
        #expect(recordReads() == reads, "a library machine's agent")
    }

    // A first logon whose agent did not install leaves no record to read, so the installation's limit names the agent.
    @Test(arguments: [false, true])
    func theInstallationsLimitNamesAnAgentThatNeverAnswered(agentAnswers: Bool) async throws {
        let supervisor = makeSupervisor(installTimeout: .seconds(1))
        exitsOnPowerOff()
        let (creation, id) = try await installingWindows(supervisor)
        firstLogonRecord(holding: [])
        if agentAnswers {
            try await supervisor.record(.agentConnected(agent: "osmates-agent 1.0"), for: id)
        }

        let reason =
            agentAnswers
            ? "Windows was not installed in time."
            : "Windows was not installed in time: the guest agent its first logon installs never answered."
        try await expectInstallationFailed(creation, id: id, name: "win", reason: reason, in: supervisor)
        #expect((recordReads() > 0) == agentAnswers)
    }

    // A daemon that restarts during the first logon reads the record of an agent that answered before it.
    @Test func anAdoptedInstallationReadsTheRecordOfAnAgentThatAnswered() async throws {
        let (id, assignment) = try await installationLeftBehind()
        let restarted = makeSupervisor()
        await restarted.resume()
        exitsOnPowerOff()
        firstLogonRecord(holding: ["agent"])

        _ = try await restarted.rejoin(assignment, state: .running, worker: 9, control: control)

        let failure = ServiceError.installationFailed(HostText(host: Self.failedFirstLogon("install the guest agent")))
        try await eventually { try await state(of: "win", in: restarted) == .interrupted(.failed(failure.explanation)) }
        #expect(await store.configurations[id] == nil)
    }
}
