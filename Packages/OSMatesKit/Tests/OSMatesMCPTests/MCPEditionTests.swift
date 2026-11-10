import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesMCP

// ADR-0164: a session on a Mac whose edition limits its machines adds one sentence to the instructions, read once when
// the client first asks, and a refusal asks the person to look at the account or the plans.
@Suite(.timeLimit(.minutes(1))) struct MCPEditionTests {
    static let limited = VirtualMachineToolbox.instructions + " " + VirtualMachineToolbox.limitSentence

    func instructions(_ harness: Harness) async throws -> (discovered: String?, initialized: String?) {
        let discovered = try await harness.modern(1, "server/discover")["result"]?["instructions"]?.stringValue
        let initialized = try await harness.request(
            2, "initialize", ["protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "test"]]
        )["result"]?["instructions"]?.stringValue
        return (discovered, initialized)
    }

    @Test func aFreeMacsSessionSaysTwoMachinesRunAtOnce() async throws {
        let edition = FakeEditionSource(.free(.account, lapse: .unreadable))
        let harness = Harness(instructions: VirtualMachineToolbox.instructions, edition: edition)

        let (discovered, initialized) = try await instructions(harness)

        #expect(discovered == Self.limited && initialized == Self.limited)
        #expect(edition.reads == 1, "read once a session")
        #expect(Self.limited.utf16.count <= ToolSchemaRules.maximumInstructions)
    }

    @Test func aMacWithoutTheLimitOrASourceThatFailsAddsNothing() async throws {
        let pro = Harness(instructions: VirtualMachineToolbox.instructions, edition: FakeEditionSource(.beta))
        #expect(try await instructions(pro).discovered == VirtualMachineToolbox.instructions)

        let failing = FakeEditionSource()
        failing.fail(with: ServiceError.serviceUnreachable("no osmatesd"))
        let unread = Harness(instructions: VirtualMachineToolbox.instructions, edition: failing)
        #expect(try await instructions(unread).initialized == VirtualMachineToolbox.instructions)
    }

    // The tools stay the same whatever the Mac runs (ADR-0102).
    @Test func toolsListIsTheSameOnAFreeMac() async throws {
        let free = Harness(instructions: VirtualMachineToolbox.instructions, edition: FakeEditionSource())
        let pro = Harness(instructions: VirtualMachineToolbox.instructions, edition: FakeEditionSource(.beta))

        #expect(
            try await free.modern(1, "tools/list")["result"]?["tools"]
                == pro.modern(1, "tools/list")["result"]?["tools"])
    }

    @Test func aRefusalAsksThePersonForTheAccountOrThePlans() throws {
        #expect(MCPRecovery.sentence(for: .accountSettings) == "Ask the person to look at OSMates Settings > Account.")
        #expect(
            MCPRecovery.sentence(for: .openPage(.plans))
                == "Ask the person to see what OSMates Pro and Team add: https://osmates.com/pricing.")
        let limit = MCPRecovery.ErrorObject(
            ServiceError.editionMachineLimit(
                machine: "dev3", running: ["dev1", "dev2"], .free(.account), canWait: true
            )
            .explanation)
        #expect(limit.kind == .temporary && limit.code == "editionMachineLimit")
        #expect(limit.actions.first?.calls.first?.tool == "vm_start")
    }
}
