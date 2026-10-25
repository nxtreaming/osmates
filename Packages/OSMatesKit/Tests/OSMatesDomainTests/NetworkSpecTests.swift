import Foundation
import OSMatesDomain
import Testing

@Suite struct NetworkSpecTests {
    let subnet: IPv4Subnet
    let guestMAC: MACAddress
    let guestAddress: IPv4Address

    init() throws {
        subnet = try #require(IPv4Subnet("192.168.205.0/24"))
        guestMAC = try #require(MACAddress("52:54:00:00:00:01"))
        guestAddress = try #require(IPv4Address("192.168.205.10"))
    }

    func spec(
        reservations: [DHCPReservation]? = nil,
        portForwards: [PortForward]? = nil,
        subnet: IPv4Subnet?? = nil
    ) -> NetworkSpec {
        NetworkSpec(
            name: "default",
            subnet: subnet ?? self.subnet,
            dhcpReservations: reservations ?? [DHCPReservation(macAddress: guestMAC, ipAddress: guestAddress)],
            portForwards: portForwards ?? [PortForward(hostPort: 18_080, guestAddress: guestAddress, guestPort: 8080)]
        )
    }

    @Test func acceptsAValidSpec() throws {
        try spec().validate()
    }

    @Test func acceptsASpecWithoutSubnetWhenNothingDependsOnIt() throws {
        try NetworkSpec(name: "default").validate()
    }

    @Test func requiresASubnetForReservations() {
        #expect(throws: NetworkSpecError.subnetRequired) { try spec(subnet: .some(nil)).validate() }
    }

    @Test func rejectsHostBitsInTheSubnet() throws {
        let subnet = try #require(IPv4Subnet("192.168.205.1/24"))
        #expect(throws: NetworkSpecError.subnetHasHostBits(subnet)) {
            try NetworkSpec(name: "default", subnet: subnet).validate()
        }
    }

    @Test(arguments: [7, 31, 32])
    func rejectsUnsupportedPrefixLengths(_ length: Int) {
        let subnet = IPv4Subnet(address: IPv4Address(0), prefixLength: length)
        #expect(throws: NetworkSpecError.invalidPrefixLength(length)) {
            try NetworkSpec(name: "default", subnet: subnet).validate()
        }
    }

    @Test(arguments: ["192.168.205.0", "192.168.205.1", "192.168.205.255"])
    func rejectsAddressesThatVmnetReserves(_ text: String) throws {
        let address = try #require(IPv4Address(text))
        let reservation = DHCPReservation(macAddress: guestMAC, ipAddress: address)
        #expect(throws: NetworkSpecError.reservedAddress(address)) {
            try spec(reservations: [reservation], portForwards: []).validate()
        }
    }

    @Test func rejectsAddressesOutsideTheSubnet() throws {
        let address = try #require(IPv4Address("10.0.0.5"))
        #expect(throws: NetworkSpecError.addressOutsideSubnet(address)) {
            try spec(portForwards: [PortForward(hostPort: 1, guestAddress: address, guestPort: 1)]).validate()
        }
    }

    @Test func rejectsDuplicateReservations() throws {
        let other = try #require(IPv4Address("192.168.205.11"))
        let reservations = [
            DHCPReservation(macAddress: guestMAC, ipAddress: guestAddress),
            DHCPReservation(macAddress: guestMAC, ipAddress: other),
        ]
        #expect(throws: NetworkSpecError.duplicateReservation(guestMAC)) {
            try spec(reservations: reservations).validate()
        }
    }

    @Test func rejectsTheSameHostPortTwiceForOneProtocol() throws {
        let rules = [
            PortForward(hostPort: 2222, guestAddress: guestAddress, guestPort: 22),
            PortForward(hostPort: 2222, guestAddress: guestAddress, guestPort: 23),
        ]
        #expect(throws: NetworkSpecError.duplicateHostPort(2222)) { try spec(portForwards: rules).validate() }
    }

    @Test func allowsTheSameHostPortForTCPAndUDP() throws {
        let rules = [
            PortForward(transportProtocol: .tcp, hostPort: 5353, guestAddress: guestAddress, guestPort: 53),
            PortForward(transportProtocol: .udp, hostPort: 5353, guestAddress: guestAddress, guestPort: 53),
        ]
        try spec(portForwards: rules).validate()
    }

    @Test func roundTripsThroughJSON() throws {
        let original = spec()
        let decoded = try JSONDecoder().decode(NetworkSpec.self, from: JSONEncoder().encode(original))
        #expect(decoded == original)
    }

    @Test func decodesTheDocumentedJSONShape() throws {
        let json = """
            {
              "name": "lab",
              "mode": "shared",
              "subnet": "192.168.205.0/24",
              "dhcpReservations": [{ "macAddress": "52:54:00:00:00:01", "ipAddress": "192.168.205.10" }],
              "portForwards": [
                { "transportProtocol": "tcp", "hostPort": 18080, "guestAddress": "192.168.205.10", "guestPort": 8080 }
              ]
            }
            """
        let decoded = try JSONDecoder().decode(NetworkSpec.self, from: Data(json.utf8))
        #expect(decoded.subnet == subnet)
        #expect(decoded.dhcpReservations.first?.ipAddress == guestAddress)
        try decoded.validate()
    }

    // ADR-0078: a shared network's NAT can send through another of the Mac's interfaces, such as a VPN's tunnel.
    @Test func takesAnExternalInterfaceOnASharedNetwork() throws {
        try NetworkSpec(name: "bed", externalInterface: "utun4").validate()
        #expect(throws: NetworkSpecError.externalInterfaceNeedsSharedMode) {
            try NetworkSpec(name: "bed", mode: .hostOnly, externalInterface: "utun4").validate()
        }
        for name in ["", "utun 4", String(repeating: "a", count: 16), "en1;"] {
            #expect(throws: NetworkSpecError.invalidExternalInterface(name)) {
                try NetworkSpec(name: "bed", externalInterface: name).validate()
            }
        }
        for spec in [NetworkSpec(name: "bed", externalInterface: "utun4"), NetworkSpec(name: "bed")] {
            #expect(try JSONDecoder().decode(NetworkSpec.self, from: JSONEncoder().encode(spec)) == spec)
        }
    }
}
