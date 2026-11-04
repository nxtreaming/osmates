import Foundation
import OSMatesDomain
import Testing

// A library machine's network: NAT, or a shared or host-only network osmatesd keeps by name (ADR-0148).
@Suite struct NetworkChoiceTests {
    @Test func parsesNatSharedAndHostOnly() {
        #expect(NetworkChoice("nat") == .nat)
        #expect(NetworkChoice("shared:lab") == .shared(name: "lab"))
        #expect(NetworkChoice("host-only:lab") == .hostOnly(name: "lab"))
        #expect(NetworkChoice("host-only:my lab") == .hostOnly(name: "my lab"))
        for refused in ["", "shared:", "host-only:", "bridged:x", "hostOnly:lab", "NAT", "shared"] {
            #expect(NetworkChoice(refused) == nil, "\(refused)")
        }
    }

    @Test func aHostOnlyChoiceIsAHostModeNetworkOfTheDaemonWithTheSameMAC() {
        let address = MACAddress.randomLocallyAdministered()
        let attachment = NetworkChoice.hostOnly(name: "lab").attachment(keeping: .nat(macAddress: address))

        #expect(
            attachment
                == .vmnet(network: NetworkSpec(name: "lab", mode: .hostOnly), ownership: .daemon, macAddress: address))
        #expect(NetworkChoice.nat.attachment(keeping: attachment) == .nat(macAddress: address))
    }

    @Test func readsAHostOnlyAttachmentBack() {
        let address = MACAddress.randomLocallyAdministered()
        let hostOnly = NetworkAttachment.vmnet(
            network: NetworkSpec(name: "lab", mode: .hostOnly), ownership: .daemon, macAddress: address)
        let shared = NetworkAttachment.vmnet(network: NetworkSpec(name: "lab"), ownership: .daemon, macAddress: address)

        #expect(NetworkChoice(hostOnly) == .hostOnly(name: "lab"))
        #expect(NetworkChoice(shared) == .shared(name: "lab"))
        #expect(NetworkChoice(.nat(macAddress: address)) == .nat)
        #expect(NetworkChoice(nil) == .nat)
    }

    @Test func describesHostOnly() {
        #expect(NetworkChoice.hostOnly(name: "lab").description == "host-only:lab")
        #expect(NetworkChoice.shared(name: "lab").description == "shared:lab")
        #expect(NetworkChoice.nat.description == "nat")
        for choice in [NetworkChoice.nat, .shared(name: "lab"), .hostOnly(name: "lab")] {
            #expect(NetworkChoice(choice.description) == choice)
        }
    }

    @Test func refusesAnEmptyHostOnlyName() throws {
        #expect(throws: NetworkSpecError.emptyName) { try NetworkChoice.hostOnly(name: " ").validate() }
        #expect(throws: NetworkSpecError.emptyName) { try NetworkChoice.shared(name: "").validate() }
        try NetworkChoice.hostOnly(name: "lab").validate()
        try NetworkChoice.nat.validate()
    }
}
