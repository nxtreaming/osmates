import Foundation
import OSMatesDomain
import Testing

// Processors, memory and the network change while a Linux library machine is shut down, within this Mac's limits
// (ADR-0079).
extension IntegrationTests {
    @Suite struct MachineSettings {
        let environment = IntegrationEnvironment.current

        func memoryInGuest(_ name: String, in environment: IntegrationEnvironment) throws -> UInt64 {
            let kilobytes = try environment.guestOutput(name, "sh", "-c", "awk '/MemTotal/ {print $2}' /proc/meminfo")
            return (UInt64(kilobytes) ?? 0) << 10
        }

        @Test(.timeLimit(.minutes(15)))
        func changesProcessorsAndMemoryWhileStopped() async throws {
            let environment = try #require(environment)
            let name = "it-settings-\(UUID().uuidString.prefix(8).lowercased())"
            try environment.run(environment.cli, "vm", "create", name, "--cpus", "2", "--memory", "2G", "--disk", "8G")
            defer { environment.remove(name) }

            try environment.run(environment.cli, "vm", "set", name, "--cpus", "3", "--memory", "3G")
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")

            #expect(try environment.guestOutput(name, "nproc") == "3")
            let memory = try memoryInGuest(name, in: environment)
            #expect(memory > (2816 << 20) && memory <= 3 << 30, "\(memory) bytes")
            #expect(throws: (any Error).self, "hardware changes only while stopped") {
                try environment.run(environment.cli, "vm", "set", name, "--cpus", "2")
            }
        }

        @Test(.timeLimit(.minutes(10)))
        func refusesValuesOverTheHostsLimits() async throws {
            let environment = try #require(environment)
            let name = "it-limits-\(UUID().uuidString.prefix(8).lowercased())"
            try environment.run(environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G")
            defer { environment.remove(name) }
            let cores = ProcessInfo.processInfo.processorCount

            #expect(throws: (any Error).self) {
                try environment.run(environment.cli, "vm", "set", name, "--cpus", String(cores + 1))
            }
            #expect(throws: (any Error).self) {
                try environment.run(environment.cli, "vm", "set", name, "--memory", "4096G")
            }
        }

        @Test(.timeLimit(.minutes(15)))
        func aSharedNetworkGivesTheGuestAnAddress() async throws {
            let environment = try #require(environment)
            let name = "it-network-\(UUID().uuidString.prefix(8).lowercased())"
            try environment.run(environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G")
            defer { environment.remove(name) }

            let changed = try environment.run(environment.cli, "vm", "set", name, "--network", "shared:it-settings")
            #expect(changed.contains("network shared:it-settings"), "\(changed)")
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")

            #expect(try environment.run(environment.cli, "status").contains("it-settings"))
            #expect(!(try environment.guestOutput(name, "hostname", "-I")).isEmpty)
        }

        // ADR-0148: the guest reaches the Mac and not the internet; the network stays in the library once it stops. The
        // same connection on NAT first shows that the internet answers this Mac's guests.
        @Test(.timeLimit(.minutes(15)))
        func aHostOnlyNetworkReachesTheMacAndNotTheInternet() async throws {
            let environment = try #require(environment)
            let id = UUID().uuidString.prefix(8).lowercased()
            let name = "it-host-only-\(id)"
            let network = "it-host-only-\(id)"
            let outside = ["timeout", "5", "bash", "-c", "exec 3<>/dev/tcp/1.1.1.1/443"]
            try environment.run(environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G")
            defer { environment.remove(name) }

            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            let onNAT = try environment.exec(name, outside)
            guard onNAT.exitCode == 0 else {
                throw UnmetNeed(
                    description: "the guest on NAT opened no connection to 1.1.1.1:443 (exit "
                        + "\(onNAT.exitCode.map(String.init) ?? "-"): \(String(decoding: onNAT.standardError, as: UTF8.self))), "
                        + "so one refused on a host-only network would show nothing")
            }
            try environment.run(environment.cli, "vm", "stop", name)
            var changed = ""
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    changed =
                        (try? environment.run(environment.cli, "vm", "set", name, "--network", "host-only:\(network)"))
                        ?? ""
                    return !changed.isEmpty
                })
            #expect(changed.contains("network host-only:\(network)"), "\(changed)")
            let started = try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            #expect(started.contains("Network: host-only on \(network)"), "\(started)")

            let address = try #require(
                try environment.guestOutput(name, "hostname", "-I").split(separator: " ").first.map(String.init))
            try environment.run(URL(filePath: "/usr/bin/nc"), "-z", "-G", "3", address, "22")
            let onHostOnly = try environment.exec(name, outside)
            #expect(onHostOnly.exitCode != 0, "the guest opened a connection to 1.1.1.1:443")
            let lookup = ContinuousClock.now
            let answer = try environment.exec(name, ["timeout", "20", "getent", "hosts", "example.com"])
            print(
                "On a host-only network, getent hosts example.com ended \(answer.exitCode.map(String.init) ?? "-") "
                    + "after \(ContinuousClock.now - lookup): "
                    + String(decoding: answer.standardOutput, as: UTF8.self))

            let networks = "\(network) (host-only: \(name); running)"
            #expect(try environment.run(environment.cli, "vm", "list").contains("Networks: "))
            #expect(try environment.run(environment.cli, "vm", "list").contains(networks))
            #expect(try environment.run(environment.cli, "status").contains("\(network) (host-only)"))

            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually {
                    !(try environment.run(environment.cli, "status").contains(network))
                })
            #expect(try environment.run(environment.cli, "vm", "list").contains("\(network) (host-only: \(name))"))
        }
    }
}
