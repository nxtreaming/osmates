import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0242: only the person's answer adds a rule an agent asks for. ADR-0243: reach and isolation are the person's.
extension AgentGateTests {
    func allowlisted(_ rules: [String] = ["pypi.org"]) async throws -> MachineConfiguration {
        let machine = try await world.machine()
        _ = try await world.supervisor.change(
            .egress(.replace(EgressPolicy(mode: .allowlist, rules: try rules.map(EgressRule.init)))), of: machine.name)
        return machine
    }

    @Test func aRequestAsksThePersonForThatRuleAlone() async throws {
        let machine = try await allowlisted()
        try await world.grant([.network], on: .machine("dev"), for: .always)
        let gate = world.gate(try await world.session())
        let request = EgressRequest(rule: try EgressRule("example.com"), reason: "curl example.com for the test")

        let ticket = try await world.ticket { _ = try await gate.change(.egress(.request(request)), of: machine.name) }
        let question = try await world.question(ticket)
        #expect(
            question.subject
                == .egress(
                    EgressQuestion(
                        machine: machine.id, machineName: "dev", rule: request.rule, reason: request.reason)))
        #expect(question.durations.isEmpty, "for this request only")
        #expect(try await world.library.machine(named: "dev").egress?.rules.contains(request.rule) == false)

        try await world.access.answer(ticket.id, with: .allow(duration: nil))
        let info = try await gate.change(.egress(.request(request)), of: machine.name)
        #expect(info.egress?.policy.rules.contains(request.rule) == true)
        #expect(info.reach != nil && info.reach?.agents == nil, "the change's answer names no client's grants")
        #expect(try await world.library.machine(named: "dev").egress?.rules.contains(request.rule) == true)

        // The answer was for that request: the next destination asks again.
        let other = EgressRequest(rule: try EgressRule("example.org"), reason: "and this one")
        _ = try await world.ticket { _ = try await gate.change(.egress(.request(other)), of: machine.name) }
    }

    @Test func aRefusedRequestLeavesTheDestinationRefused() async throws {
        let machine = try await allowlisted()
        try await world.grant([.network], on: .machine("dev"), for: .always)
        let gate = world.gate(try await world.session())
        let request = EgressRequest(rule: try EgressRule("example.com"), reason: "curl example.com")

        let ticket = try await world.ticket { _ = try await gate.change(.egress(.request(request)), of: machine.name) }
        try await world.access.answer(ticket.id, with: .deny)
        await #expect {
            _ = try await gate.change(.egress(.request(request)), of: machine.name)
        } throws: { error in
            if case ServiceError.approvalRefused = error { return true }
            return false
        }
        #expect(try await world.library.machine(named: "dev").egress?.rules == [try EgressRule("pypi.org")])
    }

    // An open machine or a rule it has asks nothing; a blocked machine is the person's to open; a request says why.
    @Test func aRequestAsksOnlyWhenARuleWouldLetItOut() async throws {
        let machine = try await allowlisted()
        try await world.grant([.network], on: .machine("dev"), for: .always)
        let gate = world.gate(try await world.session())

        let had = EgressRequest(rule: try EgressRule("pypi.org"), reason: "pip install")
        #expect(try await gate.change(.egress(.request(had)), of: machine.name).egress?.policy.mode == .allowlist)
        await #expect(throws: ServiceError.self) {
            _ = try await gate.change(
                .egress(.request(EgressRequest(rule: try EgressRule("example.com"), reason: " "))), of: machine.name)
        }
        await #expect(throws: ServiceError.self) {
            _ = try await gate.change(
                .egress(.request(EgressRequest(rule: try EgressRule("preset:github"), reason: "git clone"))),
                of: machine.name)
        }

        _ = try await world.supervisor.change(.egress(.mode(.blocked)), of: machine.name)
        await #expect {
            _ = try await gate.change(
                .egress(.request(EgressRequest(rule: try EgressRule("example.com"), reason: "curl"))),
                of: machine.name)
        } throws: { error in
            guard case ServiceError.notPermitted(let denial) = error else { return false }
            return denial.reason == .personOnly
        }
    }

    // The person reads every client's access; an agent reads its own, not the others' (ADR-0077 point 11).
    @Test func theReachNamesTheAgentsOnlyToThePerson() async throws {
        _ = try await allowlisted()
        try await world.grant([.observe, .network], on: .machine("dev"), for: .always)

        let reach = try #require(try await world.supervisor.info(of: "dev").reach)
        #expect(reach.network == MachineReach.Network(mode: .allowlist, rules: 1))
        #expect(reach.agents?.map(\.scopes) == [[.observe, .network]])

        let gate = world.gate(try await world.session())
        let seen = try #require(try await gate.info(of: "dev", includingSpace: false).reach)
        #expect(seen.agents == nil)
        #expect(seen.network == reach.network)
    }

    @Test func isolatingIsThePersons() async throws {
        let machine = try await allowlisted()
        try await world.grant([.network, .lifecycle], on: .machine("dev"), for: .always)
        let gate = world.gate(try await world.session())
        await #expect {
            _ = try await gate.isolate(machine.name, network: .blocked)
        } throws: { error in
            guard case ServiceError.notPermitted(let denial) = error else { return false }
            return denial.reason == .personOnly
        }
    }
}
