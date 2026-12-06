import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesMCP

// ADR-0195: a session on a managed Mac names the organization's keys in its instructions, and a refusal names its key
// in the error object; tools/list stays the same.
@Suite(.timeLimit(.minutes(1))) struct MCPManagedPolicyTests {
    func instructions(_ harness: Harness) async throws -> String? {
        try await harness.modern(1, "server/discover")["result"]?["instructions"]?.stringValue
    }

    @Test func aManagedMacsSessionNamesTheKeys() async throws {
        let source = FakeManagedPolicySource(ManagedPolicy(shares: false, requiredEgress: .blocked))
        let harness = Harness(instructions: VirtualMachineToolbox.instructions, policy: source)

        let instructions = try #require(try await instructions(harness))

        #expect(instructions.hasPrefix(VirtualMachineToolbox.instructions))
        #expect(instructions.contains("(AllowShares)") && instructions.contains("(RequiredEgress)"))
        #expect(instructions.hasSuffix(VirtualMachineToolbox.managedSentence))
        #expect(source.reads == 1, "read once a session")
        #expect(instructions.utf16.count <= ToolSchemaRules.maximumInstructions)
    }

    @Test func anUnmanagedMacAddsNothing() async throws {
        let harness = Harness(instructions: VirtualMachineToolbox.instructions, policy: FakeManagedPolicySource())
        #expect(try await instructions(harness) == VirtualMachineToolbox.instructions)
    }

    @Test func everyKeyAtOnceStaysWithinTheInstructionsLimit() throws {
        let closed = ManagedPolicy(
            shares: false, clipboard: false, dragAndDrop: false, remoteLocal: false, remoteNetwork: false,
            remoteTailnet: false, remoteCloudClients: false, requiredEgress: .allowlist, egressRules: [])
        let offer = ReleaseOffer(version: "10.10.10", build: "10.10.10", channel: "beta")
        let instructions = [
            VirtualMachineToolbox.instructions, try #require(closed.summary), VirtualMachineToolbox.managedSentence,
            VirtualMachineToolbox.updateSentence(offer),
        ].joined(separator: " ")
        #expect(instructions.utf16.count <= ToolSchemaRules.maximumInstructions)
    }

    // ADR-0240: a newer release osmatesd found adds one sentence, after the keys.
    @Test func aNewerReleaseAddsOneSentence() async throws {
        let offer = ReleaseOffer(version: "0.4.0", build: "0.4.0", channel: "beta")
        let source = FakeManagedPolicySource(ManagedPolicy(shares: false))
        let harness = Harness(instructions: VirtualMachineToolbox.instructions, policy: source, update: { offer })

        let instructions = try #require(try await instructions(harness))

        #expect(
            instructions.hasSuffix(
                VirtualMachineToolbox.managedSentence + " " + VirtualMachineToolbox.updateSentence(offer)))
        #expect(instructions.contains("OSMates 0.4.0 beta is available"))
        let current = Harness(instructions: VirtualMachineToolbox.instructions, update: { nil })
        #expect(try await self.instructions(current) == VirtualMachineToolbox.instructions)
    }

    @Test func toolsListIsTheSameOnAManagedMac() async throws {
        let managed = Harness(
            instructions: VirtualMachineToolbox.instructions,
            policy: FakeManagedPolicySource(ManagedPolicy(shares: false)))
        let unmanaged = Harness(instructions: VirtualMachineToolbox.instructions)

        #expect(
            try await managed.modern(1, "tools/list")["result"]?["tools"]
                == unmanaged.modern(1, "tools/list")["result"]?["tools"])
    }

    @Test func aRefusalNamesItsKeyInTheErrorObject() {
        let refusal = MCPRecovery.ErrorObject(
            ServiceError.managed(.allowClipboard, ManagedPolicy(clipboard: false)).explanation)
        #expect(refusal.code == "managedByOrganization" && refusal.kind == .failed)
        #expect(refusal.message.contains("AllowClipboard"))
        #expect(refusal.actions.isEmpty)
    }
}
