import Foundation
import OSMatesDomain
import Testing

extension IntegrationTests {
    @Suite struct Snapshots {
        let environment = IntegrationEnvironment.current

        @Test(.timeLimit(.minutes(30)))
        func revertsARunningMachineToItsMemoryAndToItsDisk() async throws {
            let environment = try #require(environment)
            let name = "it-snap-\(UUID().uuidString.prefix(8).lowercased())"
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let machine = try decoder.decode(
                MachineConfiguration.self,
                from: Data(
                    environment.run(
                        environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--json"
                    ).utf8))
            let spec = machine.spec(in: MachineBundle(library: IntegrationTests.CloudImages.library, id: machine.id))
            defer {
                environment.stop(spec)
                _ = try? environment.run(environment.cli, "vm", "delete", name)
            }
            func guest(_ command: String) throws -> String {
                try environment.guestOutput(name, "sh", "-c", "cd /root && " + command)
            }

            try environment.run(environment.cli, "vm", "start", name)
            let firstBoot = try guest("echo before > marker && sync && cat /proc/sys/kernel/random/boot_id")

            try environment.run(environment.cli, "snapshot", "create", name, "--name", "warm", "--memory")
            _ = try guest("rm marker && echo after > later && sync")
            try await Task.sleep(for: .seconds(20))
            try environment.run(environment.cli, "snapshot", "revert", name, "warm")
            #expect(try guest("cat marker") == "before")
            #expect(try guest("test -e later && echo present || echo absent") == "absent")
            #expect(try guest("cat /proc/sys/kernel/random/boot_id") == firstBoot)
            let guestTime = try #require(Double(try guest("date +%s")))
            #expect(abs(guestTime - Date.now.timeIntervalSince1970) < 5, "the guest's clock was not set")

            try environment.run(environment.cli, "snapshot", "create", name, "--name", "cold")
            _ = try guest("echo after > later && sync")
            try environment.run(environment.cli, "snapshot", "revert", name, "cold")
            // The first request waits for the machine to start and boot.
            #expect(try guest("test -e later && echo present || echo absent") == "absent")
            #expect(try guest("cat marker") == "before")
            #expect(try guest("cat /proc/sys/kernel/random/boot_id") != firstBoot)

            let listed = try decoder.decode(
                [SnapshotRecord].self,
                from: Data(environment.run(environment.cli, "snapshot", "list", name, "--json").utf8))
            #expect(listed.map(\.name) == ["warm", "cold"])
            #expect(listed.map(\.includesMemory) == [true, false])
        }
    }
}
