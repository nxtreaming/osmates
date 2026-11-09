import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// An agent's run or clone that names no machine takes the template for agents, which only the person makes
// (ADR-0162).
extension AgentGateTests {
    // A library machine of the catalog's agent-linux, made a template.
    func agentTemplate() async throws -> MachineConfiguration {
        var machine = try await world.machine("agent-linux")
        machine.source = ImageSource(image: AgentTemplate.image)
        try await world.store.update(machine)
        return try await world.supervisor.makeTemplate(of: "agent-linux")
    }

    @Test func namesTheTemplateForAgentsOrRefuses() async throws {
        try await world.grant([.lifecycle], on: .newMachines, for: .always)
        let gate = world.gate(try await world.session())

        await #expect(throws: ServiceError.noAgentTemplate) {
            try await gate.cloneMachine(CloneRequest(source: nil, name: "web", preset: .agentSandbox))
        }
        await #expect(throws: ServiceError.noAgentTemplate) {
            try await gate.startJob(.run(RunRequest(source: nil, process: Self.process)), media: nil)
        }
        await #expect(throws: ServiceError.noAgentTemplate) {
            try await gate.startJob(.cloneMachine(CloneRequest(source: nil, name: "web")), media: nil)
        }
        #expect(try await world.supervisor.library().creations.isEmpty, "an agent's request makes nothing")

        let template = try await agentTemplate()
        try await world.grant([.lifecycle], on: .machine("agent-linux"), for: .always)
        let sandbox = try await gate.cloneMachine(CloneRequest(source: nil, name: "web", preset: .agentSandbox))
        #expect(sandbox.origin?.machine == template.id && sandbox.preset == .agentSandbox)

        let job = try await gate.startJob(.cloneMachine(CloneRequest(source: nil, name: "api")), media: nil)
        #expect(job.summary == "Clone agent-linux as api")
        let ended = try await world.queue.job(job.id, waiting: .seconds(5))
        guard case .machine(let clone)? = ended.result else {
            Issue.record("The clone job ended \(ended.state): \(String(describing: ended.failure))")
            return
        }
        #expect(clone.origin?.machine == template.id && clone.creator != nil)
    }

    @Test func refusesMakingTheTemplateForAgents() async throws {
        try await world.grant([.lifecycle], on: .newMachines, for: .always)
        let gate = world.gate(try await world.session())
        let template = try #require(MachineTemplate.named(AgentTemplate.image))

        do {
            _ = try await gate.startJob(
                .createMachine(MachineRequest(template: template, name: "agent-linux")), media: nil)
            Issue.record("The agent made the template for agents.")
        } catch ServiceError.notPermitted(let denial) {
            #expect(denial.reason == .personOnly && denial.operation == "Making a template")
        }
        #expect(try await world.supervisor.library().creations.isEmpty)
    }
}
