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
    }
}
