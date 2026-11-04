import Foundation
import OSMatesDomain
import Testing

// Spike S3b: machines survive `osmatesd` exiting, and a restarted daemon learns them again. Report:
// docs/spikes/2026-10-07-s3b-daemon-restart.md. Decision: ADR-0008.
extension IntegrationTests {
    @Suite struct DaemonRestart {
        let environment = IntegrationEnvironment.current

        func sharedNetworkMachine(
            named name: String,
            on network: String,
            in environment: IntegrationEnvironment
        ) throws -> (url: URL, spec: VirtualMachineSpec) {
            try environment.makeMachine(
                named: name,
                network: .vmnet(
                    network: NetworkSpec(name: network), ownership: .daemon, macAddress: .randomLocallyAdministered())
            )
        }

        func subnet(of address: String) -> Substring {
            address[..<(address.lastIndex(of: ".") ?? address.endIndex)]
        }

        func snapshots(of name: String, in environment: IntegrationEnvironment) throws -> [SnapshotRecord] {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(
                [SnapshotDetails].self,
                from: Data(environment.run(environment.cli, "snapshot", "list", name, "--json").utf8)
            ).map(\.record)
        }

        // The worker hands a restarted osmatesd the lease its window shows, while the session's process runs; the
        // session takes no second snapshot (ADR-0077).
        @Test(.timeLimit(.minutes(10))) func aLeaseOutlivesADaemonRestart() async throws {
            let environment = try #require(environment)
            let name = "lease-restart-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates")
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }
            #expect(try session.call("control_acquire", ["vm": name])["isError"] == nil)
            let before = try snapshots(of: name, in: environment)
            #expect(before.filter { $0.session != nil }.count == 1)

            try environment.killDaemon()

            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    (try? environment.run(environment.cli, "vm", "control", name))?.contains("is driving") == true
                })
            #expect(try session.call("vm_exec", ["vm": name, "argv": ["true"]])["isError"] == nil)
            // What a snapshot frees grows as the guest writes to the disk it shares (ADR-0079), so only the snapshots
            // and their session marks count.
            let after = try snapshots(of: name, in: environment)
            #expect(after.map(\.id) == before.map(\.id))
            #expect(after.map(\.session) == before.map(\.session))
        }

        @Test(.timeLimit(.minutes(10))) func aRestartedDaemonLearnsTheRunningMachinesAgain() async throws {
            let environment = try #require(environment)
            let machine = try environment.makeMachine(
                named: "s3b-relearn",
                network: .vmnet(
                    network: NetworkSpec(name: "integration-relearn"),
                    ownership: .worker,
                    macAddress: .randomLocallyAdministered()
                )
            )
            defer { environment.stop(machine.spec) }
            try environment.start(machine)
            // The worker's process identifier is known once it checks in.
            var checkedIn: Int32?
            _ = try await environment.eventually {
                checkedIn = try environment.status(of: machine.spec)?.workerProcessIdentifier
                return checkedIn != nil
            }
            let worker = try #require(checkedIn)
            let daemon = try environment.daemonProcessIdentifier()

            try environment.killDaemon()

            let relearned = try await environment.eventually {
                let status = try environment.status(of: machine.spec)
                return status?.state == .running && status?.workerProcessIdentifier == worker
            }
            #expect(relearned, "osmatesd did not learn the running machine again")
            #expect(try environment.daemonProcessIdentifier() != daemon)

            try environment.run(environment.cli, "vm", "stop", machine.spec.id.description)
            // The test guest ignores the power button; the worker stops it after 30 seconds.
            let stopped = try await environment.eventually(timeout: .seconds(60)) { kill(worker, 0) != 0 }
            #expect(stopped, "The worker did not quit after `osmates vm stop`")
        }

        @Test(.timeLimit(.minutes(10)))
        func aMachineOnASharedNetworkReconnectsAfterTheDaemonRestarts() async throws {
            let environment = try #require(environment)
            let machine = try sharedNetworkMachine(named: "s3b-rejoin", on: "integration-rejoin", in: environment)
            defer { environment.stop(machine.spec) }
            try environment.start(machine)
            _ = try #require(try await environment.guestAddress(of: machine.spec))

            try environment.killDaemon()

            let renewed = try await environment.renewedAddress(of: machine.spec)
            let address = try #require(renewed, "\(machine.spec.name) did not renew its address")
            #expect(await environment.httpReply(from: address) == "osmates-test-guest \(address)")
            #expect(
                try environment.status(of: machine.spec)?.detail
                    == "Joined a new shared network after osmatesd restarted.")
        }

        // A filtered run on a shared network takes the network osmatesd makes again through a new port of its filter,
        // and keeps its policy: the Mac still connects, nothing else changes (ADR-0086 decision 2).
        @Test(.timeLimit(.minutes(10)))
        func aFilteredRunOnASharedNetworkRejoinsWithItsPolicy() async throws {
            let environment = try #require(environment)
            var machine = try sharedNetworkMachine(named: "s3b-egress", on: "integration-egress", in: environment)
            machine.spec.egress = .blocked
            try JSONEncoder().encode(machine.spec).write(to: machine.url)
            defer { environment.stop(machine.spec) }
            try environment.start(machine)
            let before = try #require(try await environment.guestAddress(of: machine.spec))

            try environment.killDaemon()

            let renewed = try #require(try await environment.renewedAddress(of: machine.spec), "no new address")
            print("SF-05 filtered rejoin: \(subnet(of: before)).0/24 then \(subnet(of: renewed)).0/24")
            #expect(await environment.httpReply(from: renewed) == "osmates-test-guest \(renewed)", "the Mac connects")
            let output = try IntegrationEnvironment.run(environment.cli, ["vm", "egress", machine.spec.name, "--json"])
            let status = try JSONDecoder().decode(EgressStatus.self, from: Data(output.utf8))
            #expect(status.run == .filtered && status.policy.mode == .blocked, "\(status)")
        }

        @Test(
            .timeLimit(.minutes(10)),
            .requiresTwoGuests("Its check is that both machines come back on one network"))
        func machinesOnASharedNetworkReconnectAfterTheDaemonRestarts() async throws {
            let environment = try #require(environment)
            let machines = try ["s3b-shared-one", "s3b-shared-two"].map { name in
                try sharedNetworkMachine(named: name, on: "integration-restart", in: environment)
            }
            defer {
                for machine in machines { environment.stop(machine.spec) }
            }
            for machine in machines {
                try environment.start(machine)
                _ = try #require(try await environment.guestAddress(of: machine.spec))
            }

            try environment.killDaemon()

            var addresses: [String] = []
            for machine in machines {
                let address = try #require(
                    try await environment.renewedAddress(of: machine.spec),
                    "\(machine.spec.name) did not renew its address")
                #expect(await environment.httpReply(from: address) == "osmates-test-guest \(address)")
                #expect(
                    try environment.status(of: machine.spec)?.detail
                        == "Joined a new shared network after osmatesd restarted.")
                addresses.append(address)
            }
            #expect(Set(addresses.map(subnet)).count == 1, "The machines are on different networks: \(addresses)")
        }

        // Canary: a vmnet network ends with the process that created it, so machines on a shared network lose it
        // while `osmatesd` is gone (ADR-0008, point 2). The daemon is unregistered to keep it gone, then registered
        // again, after which the machine reconnects.
        @Test(.timeLimit(.minutes(10))) func aSharedNetworkEndsWithTheDaemon() async throws {
            let environment = try #require(environment)
            let machine = try sharedNetworkMachine(named: "s3b-outage", on: "integration-outage", in: environment)
            defer { environment.stop(machine.spec) }
            try environment.start(machine)
            let address = try #require(try await environment.guestAddress(of: machine.spec))

            try environment.unregisterDaemon()
            defer { _ = try? environment.registerDaemon() }
            try await Task.sleep(for: .seconds(2))
            let reply = await environment.httpReply(from: address)
            withKnownIssue("A vmnet network ends with the process that created it") {
                #expect(reply != nil)
            }

            try environment.registerDaemon()
            try environment.ensureDaemonRunsFromApp()
            let renewed = try #require(
                try await environment.renewedAddress(of: machine.spec), "The machine did not reconnect")
            #expect(await environment.httpReply(from: renewed) == "osmates-test-guest \(renewed)")
        }
    }
}
