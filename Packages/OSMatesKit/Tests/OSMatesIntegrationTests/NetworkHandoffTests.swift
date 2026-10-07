import Foundation
import OSMatesDomain
import Testing

/// Spike S3: vmnet networks that `osmatesd` owns and hands to workers. Report:
/// docs/spikes/2026-10-06-s3-network-handoff.md. Decision: ADR-0008.
extension IntegrationTests {
    @Suite struct NetworkHandoff {
        let environment = IntegrationEnvironment.current

        static let sharedNetwork = NetworkSpec(name: "integration-shared")

        @Test func workersShareANetworkOwnedByTheDaemon() async throws {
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

        @Test func aWorkerOwnedNetworkIsPrivateToItsMachine() async throws {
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

        /// Canary: networks with an explicit subnet get no host interface on macOS 27.0 (ADR-0008, point 3).
        @Test func explicitSubnetCarriesTraffic() async throws {
            let environment = try #require(environment)
            let subnet = try #require(IPv4Subnet("192.168.209.0/24"))
            let machine = try environment.makeMachine(
                named: "s3-subnet",
                network: .vmnet(
                    network: NetworkSpec(name: "integration-subnet", subnet: subnet),
                    ownership: .worker,
                    macAddress: .randomLocallyAdministered()
                ),
                kernelOptions: "osmates.address=192.168.209.10/24"
            )
            defer { environment.stop(machine.spec) }
            try environment.start(machine)
            _ = try await environment.waitForConsole(machine.spec, containing: "OSMATES-TEST-GUEST ready")

            let reply = await environment.httpReply(from: "192.168.209.10")
            withKnownIssue("A vmnet network with an explicit subnet carries no traffic on macOS 27.0") {
                #expect(reply != nil)
            }
        }

        /// Canary: a network ends with the process that created it, and the machines on it are not told (ADR-0008,
        /// point 2).
        @Test func machinesKeepTheirNetworkWhenTheDaemonExits() async throws {
            let environment = try #require(environment)
            let machine = try environment.makeMachine(
                named: "s3-daemon-exit",
                network: .vmnet(
                    network: Self.sharedNetwork, ownership: .daemon, macAddress: .randomLocallyAdministered())
            )
            defer { environment.stop(machine.spec) }
            try environment.start(machine)
            let address = try #require(try await environment.guestAddress(of: machine.spec))

            try environment.killDaemon()
            try await Task.sleep(for: .seconds(2))

            let reply = await environment.httpReply(from: address)
            withKnownIssue("A vmnet network ends with the process that created it") {
                #expect(reply != nil)
            }
        }
    }
}
