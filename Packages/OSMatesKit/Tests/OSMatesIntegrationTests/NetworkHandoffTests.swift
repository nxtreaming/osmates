import Foundation
import OSMatesDomain
import Testing

// Spike S3: vmnet networks that `osmatesd` owns and hands to workers. Report:
// docs/spikes/2026-10-06-s3-network-handoff.md. Decision: ADR-0008.
extension IntegrationTests {
    @Suite struct NetworkHandoff {
        let environment = IntegrationEnvironment.current

        static let sharedNetwork = NetworkSpec(name: "integration-shared")

        @Test(
            .timeLimit(.minutes(5)),
            .requiresTwoGuests("Its second machine reaches the first across the network osmatesd owns"))
        func workersShareANetworkOwnedByTheDaemon() async throws {
            let environment = try #require(environment)
            let first = try environment.makeMachine(
                named: "s3-first",
                network: .vmnet(
                    network: Self.sharedNetwork, ownership: .daemon, macAddress: .randomLocallyAdministered())
            )
            defer { environment.stop(first.spec) }
            try environment.start(first)

            let address = try #require(try await environment.guestAddress(of: first.spec))
            #expect(await environment.httpReply(from: address) == "osmates-test-guest \(address)")

            let second = try environment.makeMachine(
                named: "s3-second",
                network: .vmnet(
                    network: Self.sharedNetwork, ownership: .daemon, macAddress: .randomLocallyAdministered()),
                kernelOptions: "osmates.peer=\(address)"
            )
            defer { environment.stop(second.spec) }
            try environment.start(second)

            let peer = try await environment.waitForConsole(second.spec, containing: "OSMATES-TEST-GUEST peer=")
            #expect(peer?.hasSuffix(" reachable") == true, "Peer check: \(peer ?? "none")")
        }

        @Test(.timeLimit(.minutes(5))) func aWorkerOwnedNetworkIsPrivateToItsMachine() async throws {
            let environment = try #require(environment)
            let machine = try environment.makeMachine(
                named: "s3-private",
                network: .vmnet(
                    network: NetworkSpec(name: "integration-private"),
                    ownership: .worker,
                    macAddress: .randomLocallyAdministered()
                )
            )
            defer { environment.stop(machine.spec) }
            try environment.start(machine)

            let address = try #require(try await environment.guestAddress(of: machine.spec))
            #expect(await environment.httpReply(from: address) == "osmates-test-guest \(address)")
        }

        static let hostOnlyNetwork = NetworkSpec(name: "integration-host-only", mode: .hostOnly)

        // ADR-0148: a host-mode network crosses from osmatesd to the worker as a shared one does; its guest reaches
        // the Mac and not the internet.
        @Test(.timeLimit(.minutes(5))) func aHostOnlyNetworkOfTheDaemonReachesTheMacAndNotTheInternet() async throws {
            let environment = try #require(environment)
            let machine = try environment.makeMachine(
                named: "nw02-host-only",
                network: .vmnet(
                    network: Self.hostOnlyNetwork, ownership: .daemon, macAddress: .randomLocallyAdministered()),
                kernelOptions: "osmates.peer=1.1.1.1 osmates.lookup=example.com"
            )
            defer { environment.stop(machine.spec) }
            try environment.start(machine)

            let address = try #require(try await environment.guestAddress(of: machine.spec))
            #expect(await environment.httpReply(from: address) == "osmates-test-guest \(address)")
            let peer = try await environment.waitForConsole(machine.spec, containing: "OSMATES-TEST-GUEST peer=")
            #expect(peer?.hasSuffix(" unreachable") == true, "Peer check: \(peer ?? "none")")
            // Host mode's DHCP names no name server (probe P1), so the test guest has none to ask.
            let lookup = try await environment.waitForConsole(machine.spec, containing: "OSMATES-TEST-GUEST lookup=")
            #expect(lookup?.hasSuffix("lookup=example.com none") == true, "Lookup: \(lookup ?? "none")")
        }

        @Test(
            .timeLimit(.minutes(5)),
            .requiresTwoGuests("Its second machine reaches the first across a host-only network osmatesd owns"))
        func machinesOnAHostOnlyNetworkReachEachOther() async throws {
            let environment = try #require(environment)
            let first = try environment.makeMachine(
                named: "nw02-first",
                network: .vmnet(
                    network: Self.hostOnlyNetwork, ownership: .daemon, macAddress: .randomLocallyAdministered())
            )
            defer { environment.stop(first.spec) }
            try environment.start(first)
            let address = try #require(try await environment.guestAddress(of: first.spec))

            let second = try environment.makeMachine(
                named: "nw02-second",
                network: .vmnet(
                    network: Self.hostOnlyNetwork, ownership: .daemon, macAddress: .randomLocallyAdministered()),
                kernelOptions: "osmates.peer=\(address)"
            )
            defer { environment.stop(second.spec) }
            try environment.start(second)

            let peer = try await environment.waitForConsole(second.spec, containing: "OSMATES-TEST-GUEST peer=")
            #expect(peer?.hasSuffix(" reachable") == true, "Peer check: \(peer ?? "none")")
        }

        // Networks with an explicit subnet carry traffic once vmnet takes the subnet by the Mac's address on it
        // (ADR-0008 point 3, ADR-0148 point 8, probe NW-02 P1). The guest takes its address from DHCP.
        @Test(.timeLimit(.minutes(5))) func explicitSubnetCarriesTraffic() async throws {
            try await expectsTrafficOnASubnet(of: .shared, named: "s3-subnet")
        }

        @Test(.timeLimit(.minutes(5))) func explicitSubnetCarriesTrafficOnAHostOnlyNetwork() async throws {
            try await expectsTrafficOnASubnet(of: .hostOnly, named: "nw02-subnet")
        }

        private func expectsTrafficOnASubnet(of mode: NetworkSpec.Mode, named name: String) async throws {
            let environment = try #require(environment)
            let subnet = try #require(IPv4Subnet("192.168.209.0/24"))
            let machine = try environment.makeMachine(
                named: name,
                network: .vmnet(
                    network: NetworkSpec(name: "integration-\(name)", mode: mode, subnet: subnet),
                    ownership: .worker,
                    macAddress: .randomLocallyAdministered()
                )
            )
            defer { environment.stop(machine.spec) }
            try environment.start(machine)
            let address = try #require(try await environment.guestAddress(of: machine.spec))
            #expect(IPv4Address(address).map(subnet.contains) == true, "\(address)")
            #expect(await environment.httpReply(from: address) == "osmates-test-guest \(address)")
        }
    }
}
