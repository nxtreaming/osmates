import OSMatesDomain
import Testing

@testable import OSMatesVmnet

// vmnet reports a subnet by the Mac's address on it, the subnet's second (FX-129).
@Suite struct VmnetNetworkSubnetTests {
    @Test func aChosenSubnetReportedByTheMacsAddressIsItsNetwork() {
        let subnet = VmnetNetwork.subnet(reported: 0xC0A8_4001, mask: 0xFFFF_FF00)

        #expect(subnet == IPv4Subnet("192.168.64.0/24"))
        #expect(subnet.hostAddress == IPv4Address(0xC0A8_4001))
    }

    @Test func aSetSubnetIsReportedByTheAddressItWasSetBy() {
        let subnet = VmnetNetwork.subnet(reported: 0x0A4D_0001, mask: 0xFFFF_FF00)

        #expect(subnet == IPv4Subnet("10.77.0.0/24"))
        #expect(subnet.hostAddress == IPv4Address(0x0A4D_0001))
    }
}
