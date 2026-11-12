import Foundation
import OSMatesDomain
import Testing

// A library network's fixed addresses live in its own record, by machine and MAC address (ADR-0148 point 8, amended).
@Suite struct NetworkRecordTests {
    static func machine(_ name: String, _ choice: NetworkChoice) -> MachineConfiguration {
        KnownNetworkTests.machine(name, choice)
    }

    static func address(_ text: String) throws -> IPv4Address {
        try #require(IPv4Address(text))
    }

    static let lab = NetworkSpec(name: "lab", mode: .hostOnly)

    static func mac(of machine: MachineConfiguration) throws -> MACAddress {
        try #require(machine.network?.macAddress)
    }

    static func assign(
        _ text: String, to machine: MachineConfiguration, on network: NetworkSpec? = lab,
        in records: NetworkRecords = NetworkRecords(), library: [MachineConfiguration]
    ) throws -> NetworkRecords {
        try records.assigning(
            try address(text), to: machine.id, macAddress: try mac(of: machine), on: network, library: library)
    }

    @Test func theFirstAddressGivesTheNetworkItsSlash24AndAReservationByMAC() throws {
        let dev = Self.machine("dev", .hostOnly(name: "lab"))

        let records = try Self.assign("192.168.70.10", to: dev, library: [dev])

        let spec = records.spec(for: Self.lab)
        #expect(spec.subnet == IPv4Subnet("192.168.70.0/24"))
        #expect(
            spec.dhcpReservations == [
                DHCPReservation(macAddress: try Self.mac(of: dev), ipAddress: try Self.address("192.168.70.10"))
            ])
        #expect(spec.mode == .hostOnly)
        try spec.validate()
        #expect(records.address(of: dev, library: [dev], running: []) == (try Self.address("192.168.70.10")))
    }

    @Test func anotherAddressOnTheNetworkStaysInItsSubnet() throws {
        let dev = Self.machine("dev", .hostOnly(name: "lab"))
        let web = Self.machine("web", .hostOnly(name: "lab"))
        let records = try Self.assign("192.168.70.10", to: dev, library: [dev, web])

        #expect(
            throws: FixedAddressRefusal.outsideSubnet(
                try Self.address("10.0.0.5"), network: "lab", subnet: try #require(IPv4Subnet("192.168.70.0/24")))
        ) {
            _ = try Self.assign("10.0.0.5", to: web, in: records, library: [dev, web])
        }
        let both = try Self.assign("192.168.70.11", to: web, in: records, library: [dev, web])
        #expect(
            both.spec(for: Self.lab).dhcpReservations.map(\.ipAddress.description) == [
                "192.168.70.10", "192.168.70.11",
            ])
    }

    @Test func twoMachinesNeverHoldOneAddress() throws {
        let dev = Self.machine("dev", .hostOnly(name: "lab"))
        let web = Self.machine("web", .hostOnly(name: "lab"))
        let records = try Self.assign("192.168.70.10", to: dev, library: [dev, web])

        #expect(throws: FixedAddressRefusal.taken(try Self.address("192.168.70.10"), network: "lab", machine: "dev")) {
            _ = try Self.assign("192.168.70.10", to: web, in: records, library: [dev, web])
        }
    }

    @Test func theNetworksOwnAddressesAreNoMachines() throws {
        let dev = Self.machine("dev", .hostOnly(name: "lab"))
        let subnet = try #require(IPv4Subnet("192.168.70.0/24"))
        for text in ["192.168.70.0", "192.168.70.1", "192.168.70.255"] {
            #expect(throws: FixedAddressRefusal.reservedAddress(try Self.address(text), subnet: subnet)) {
                _ = try Self.assign(text, to: dev, library: [dev])
            }
        }
        #expect(subnet.assignable.lowerBound.description == "192.168.70.2")
        #expect(subnet.assignable.upperBound.description == "192.168.70.254")
    }

    @Test func onlyPrivateAddressesAreTaken() throws {
        let dev = Self.machine("dev", .hostOnly(name: "lab"))
        #expect(throws: FixedAddressRefusal.notPrivate(try Self.address("8.8.8.10"))) {
            _ = try Self.assign("8.8.8.10", to: dev, library: [dev])
        }
        for text in ["10.20.30.40", "172.16.5.9", "172.31.255.2", "192.168.1.20"] {
            _ = try Self.assign(text, to: dev, library: [dev])
        }
        #expect(throws: FixedAddressRefusal.notPrivate(try Self.address("172.32.0.10"))) {
            _ = try Self.assign("172.32.0.10", to: dev, library: [dev])
        }
    }

    @Test func aSubnetAnotherNetworkHasIsRefused() throws {
        let dev = Self.machine("dev", .hostOnly(name: "lab"))
        let web = Self.machine("web", .shared(name: "ci"))
        let records = try Self.assign("192.168.70.10", to: dev, library: [dev, web])

        #expect(throws: FixedAddressRefusal.subnetTaken(try #require(IPv4Subnet("192.168.70.0/24")), network: "lab")) {
            _ = try Self.assign(
                "192.168.70.20", to: web, on: NetworkSpec(name: "ci"), in: records, library: [dev, web])
        }
    }

    @Test func natAndSpecFileNetworksTakeNoFixedAddress() throws {
        let dev = Self.machine("dev", .nat)
        #expect(throws: FixedAddressRefusal.needsNamedNetwork) {
            _ = try Self.assign("192.168.70.10", to: dev, on: nil, library: [dev])
        }
        #expect(throws: FixedAddressRefusal.needsNamedNetwork) {
            _ = try Self.assign(
                "192.168.70.10", to: dev, on: NetworkSpec(name: "x", externalInterface: "utun4"), library: [dev])
        }
        #expect(throws: FixedAddressRefusal.needsNamedNetwork) {
            try MachineSettingChange.network(.nat, address: try Self.address("192.168.70.10"))
                .validate(for: MachineSettingChangeTests.spec(of: dev))
        }
    }

    @Test func noAddressTakesTheMachinesAwayAndAnEmptyRecordGoes() throws {
        let dev = Self.machine("dev", .hostOnly(name: "lab"))
        let records = try Self.assign("192.168.70.10", to: dev, library: [dev])

        let cleared = try records.assigning(
            nil, to: dev.id, macAddress: try Self.mac(of: dev), on: Self.lab, library: [dev])

        #expect(cleared.records.isEmpty)
        #expect(cleared.spec(for: Self.lab) == Self.lab)
        #expect(cleared.changed(from: records) == ["lab"])
    }

    @Test func aMachineThatLeftItsNetworkHoldsNothingThere() throws {
        let dev = Self.machine("dev", .hostOnly(name: "lab"))
        var web = Self.machine("web", .hostOnly(name: "lab"))
        let records = try Self.assign("192.168.70.10", to: dev, library: [dev, web])
        var moved = dev
        moved.network = NetworkChoice.nat.attachment(keeping: dev.network)

        #expect(records.kept(by: [moved, web]).records.isEmpty)
        let given = try Self.assign("192.168.70.10", to: web, in: records, library: [moved, web])
        #expect(
            given.spec(for: Self.lab).dhcpReservations == [
                DHCPReservation(macAddress: try Self.mac(of: web), ipAddress: try Self.address("192.168.70.10"))
            ])
        // A machine whose MAC address changed holds nothing either.
        web.network = .vmnet(network: Self.lab, ownership: .daemon, macAddress: .randomLocallyAdministered())
        #expect(given.kept(by: [moved, web]).records.isEmpty)
    }

    @Test func aRunningNetworkKeepsTheSpecItWasMadeWith() throws {
        let dev = Self.machine("dev", .hostOnly(name: "lab"))
        let records = try Self.assign("192.168.70.10", to: dev, library: [dev])
        var moved = dev
        moved.network = NetworkChoice.nat.attachment(keeping: dev.network)
        let made = records.spec(for: Self.lab)

        #expect(records.spec(for: Self.lab, library: [moved], running: [made]) == made)
        #expect(records.spec(for: Self.lab, library: [moved], running: []) == Self.lab)
        #expect(records.keeping(["lab"], from: records) == records)
    }

    @Test func anotherKindOfTheNameIsPlain() throws {
        let dev = Self.machine("dev", .hostOnly(name: "lab"))
        let records = try Self.assign("192.168.70.10", to: dev, library: [dev])

        #expect(records.spec(for: NetworkSpec(name: "lab")) == NetworkSpec(name: "lab"))
    }

    @Test func recordsDecodeAsTheyAreWritten() throws {
        let dev = Self.machine("dev", .hostOnly(name: "lab"))
        let records = try Self.assign("192.168.70.10", to: dev, library: [dev])

        let data = try JSONEncoder().encode(records)

        #expect(try JSONDecoder().decode(NetworkRecords.self, from: data) == records)
        #expect(String(decoding: data, as: UTF8.self).contains("\"192.168.70.0\\/24\""))
    }

    @Test func refusalsSayWhatToDo() throws {
        let running = FixedAddressRefusal.networkRuns(network: "lab", machines: ["web", "db"]).explanation
        #expect(running.kind == .temporary)
        #expect(running.description.contains("lab runs for web and db"))
        #expect(running.actions == [.shutDown(machine: "web"), .shutDown(machine: "db")])
        let taken = FixedAddressRefusal.taken(try Self.address("192.168.70.10"), network: "lab", machine: "dev")
        #expect(taken.explanation.kind == .wrongInput)
        #expect(
            taken.description
                == "192.168.70.10 is dev's fixed address on lab. Use another address, or take dev's away first.")
    }
}

// The Mac's uplink a shared network's NAT sends through (ADR-0078 point 12, amended).
@Suite struct NetworkUplinkTests {
    @Test func aTunnelRouteIsTheUplinkAndAnyOtherIsTheDefault() {
        #expect(
            NetworkUplink(route: HostRoute(interface: "utun4", isTunnel: true), mtu: 1420)
                == .tunnel(interface: "utun4", mtu: 1420))
        #expect(NetworkUplink(route: HostRoute(interface: "en0", isTunnel: false), mtu: 1500) == .default)
        #expect(NetworkUplink(route: nil, mtu: nil) == .default)
    }

    @Test func aPlainSharedNetworkSendsThroughTheTunnel() {
        let tunnel = NetworkUplink.tunnel(interface: "utun4", mtu: 1420)

        #expect(
            NetworkSpec(name: "nat").following(tunnel, carriesMTU: false)
                == NetworkSpec(name: "nat", externalInterface: "utun4"))
        #expect(
            NetworkSpec(name: "nat").following(tunnel, carriesMTU: true)
                == NetworkSpec(name: "nat", externalInterface: "utun4", mtu: 1420))
        #expect(NetworkSpec(name: "nat").following(.default, carriesMTU: true) == NetworkSpec(name: "nat"))
    }

    @Test func hostOnlyAndANamedInterfaceStayAsTheyAre() {
        let tunnel = NetworkUplink.tunnel(interface: "utun4", mtu: 1420)
        let hostOnly = NetworkSpec(name: "lab", mode: .hostOnly)
        let named = NetworkSpec(name: "x", externalInterface: "utun2")

        #expect(hostOnly.following(tunnel, carriesMTU: true) == hostOnly)
        #expect(named.following(tunnel, carriesMTU: true) == named)
        #expect(!hostOnly.followsUplink && !named.followsUplink && NetworkSpec(name: "nat").followsUplink)
    }

    @Test func theTunnelsMTUStaysWithinWhatALinkTakes() {
        #expect(NetworkUplink.tunnel(interface: "utun4", mtu: 1280).mtu == 1280)
        #expect(NetworkUplink.tunnel(interface: "utun4", mtu: 1000).mtu == 1280)
        #expect(NetworkUplink.tunnel(interface: "utun4", mtu: 16384).mtu == 1500)
        #expect(NetworkUplink.tunnel(interface: "utun4", mtu: nil).mtu == nil)
        #expect(NetworkUplink.default.mtu == nil)
    }

    @Test func aSpecsMTUIsChecked() throws {
        #expect(throws: NetworkSpecError.invalidMTU(9000)) { try NetworkSpec(name: "nat", mtu: 9000).validate() }
        #expect(throws: NetworkSpecError.invalidMTU(576)) { try NetworkSpec(name: "nat", mtu: 576).validate() }
        try NetworkSpec(name: "nat", mtu: 1420).validate()
        #expect(!NetworkSpec(name: "nat", mtu: 1420).isPlain)
    }

    // Only the worker sets a network's MTU: a spec file, a lease and a listing carry none.
    @Test func anMTUIsNeverEncodedOrDecoded() throws {
        let encoded = try JSONEncoder().encode(NetworkSpec(name: "nat", externalInterface: "utun4", mtu: 1420))
        #expect(!String(decoding: encoded, as: UTF8.self).contains("mtu"))
        let file = Data(#"{"name":"lab","mode":"shared","dhcpReservations":[],"mtu":1280}"#.utf8)
        #expect(try JSONDecoder().decode(NetworkSpec.self, from: file) == NetworkSpec(name: "lab"))
    }
}
