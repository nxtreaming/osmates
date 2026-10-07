import Foundation
import OSMatesDomain
import Testing

/// Snapshots of a running library machine (ADR-0013), checked from inside the guest over SSH: a snapshot with
/// memory resumes the same boot with the disk as it was, and a disk-only snapshot boots the disk as it was.
extension IntegrationTests {
    @Suite struct Snapshots {
        let environment = IntegrationEnvironment.current

        @Test(.timeLimit(.minutes(30)))
        func revertsARunningMachineToItsMemoryAndToItsDisk() async throws {
            let environment = try #require(environment)
            let name = "it-snap-\(UUID().uuidString.prefix(8).lowercased())"
            let key = try environment.makeSSHKey(named: name)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let machine = try decoder.decode(
                MachineConfiguration.self,
                from: Data(
                    environment.run(
                        environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates",
                        "--ssh-key", key.appendingPathExtension("pub").path, "--json"
                    ).utf8))
            let spec = machine.spec(in: MachineBundle(library: IntegrationTests.CloudImages.library, id: machine.id))
            defer {
                environment.stop(spec)
                _ = try? environment.run(environment.cli, "vm", "delete", name)
            }
            var address = ""
            func guest(_ command: String) throws -> String {
                try environment.ssh(address, user: "osmates", key: key, command)
            }

            try environment.run(environment.cli, "vm", "start", name)
            address = try #require(try await readyAddress(of: spec, in: environment))
            let firstBoot = try guest("echo before > marker && sync && cat /proc/sys/kernel/random/boot_id")

            // With memory: the guest resumes the same boot, with the files it had.
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "warm", "--memory")
            _ = try guest("rm marker && echo after > later && sync")
            try environment.run(environment.cli, "snapshot", "revert", name, "warm")
            #expect(try await environment.eventually(timeout: .seconds(60)) { (try? guest("true")) != nil })
            #expect(try guest("cat marker") == "before")
            #expect(try guest("test -e later && echo present || echo absent") == "absent")
            #expect(try guest("cat /proc/sys/kernel/random/boot_id") == firstBoot)

            // Disk only: the guest boots again from the disk as it was.
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "cold")
            _ = try guest("echo after > later && sync")
            try environment.run(environment.cli, "snapshot", "revert", name, "cold")
            address = try #require(try await readyAddress(of: spec, in: environment))
            #expect(try guest("test -e later && echo present || echo absent") == "absent")
            #expect(try guest("cat marker") == "before")
            #expect(try guest("cat /proc/sys/kernel/random/boot_id") != firstBoot)

            let listed = try decoder.decode(
                [SnapshotRecord].self,
                from: Data(environment.run(environment.cli, "snapshot", "list", name, "--json").utf8))
            #expect(listed.map(\.name) == ["warm", "cold"])
            #expect(listed.map(\.includesMemory) == [true, false])
        }

        /// The address in the guest's readiness line, once it has booted.
        func readyAddress(of spec: VirtualMachineSpec, in environment: IntegrationEnvironment) async throws -> String? {
            let line = try await environment.waitForConsole(
                spec, containing: CloudInitSeed.readyMarker, timeout: .seconds(120))
            return line?.split(separator: " ").dropFirst().first.map(String.init)
        }
    }
}
