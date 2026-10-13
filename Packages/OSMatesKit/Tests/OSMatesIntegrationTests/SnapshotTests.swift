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

        // ADR-0048: a machine the person paused stays paused through its snapshots; one without memory skips the
        // guest's flush, which a held guest cannot answer, and is crash-consistent.
        @Test(.timeLimit(.minutes(20)))
        func snapshotsAPausedMachine() async throws {
            let environment = try #require(environment)
            let name = "it-paused-\(UUID().uuidString.prefix(8).lowercased())"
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
            try environment.run(environment.cli, "vm", "start", name)
            _ = try environment.guestOutput(name, "sh", "-c", "echo before > /root/marker && sync")

            try environment.run(environment.cli, "vm", "pause", name)
            let started = ContinuousClock.now
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "held")
            #expect(ContinuousClock.now - started < .seconds(10), "no wait for a flush the guest cannot answer")
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "held-memory", "--memory")

            #expect(try environment.status(of: spec)?.state == .paused)
            let listed = try decoder.decode(
                [SnapshotRecord].self,
                from: Data(environment.run(environment.cli, "snapshot", "list", name, "--json").utf8))
            #expect(listed.map(\.name) == ["held", "held-memory"])
            #expect(listed.map(\.isCrashConsistent) == [true, false])
            try environment.run(environment.cli, "vm", "resume", name)
            #expect(try environment.guestOutput(name, "cat", "/root/marker") == "before")
            #expect(
                try await environment.eventually(timeout: .seconds(10)) {
                    let guestTime = try #require(Double(try environment.guestOutput(name, "date", "+%s")))
                    return abs(guestTime - Date.now.timeIntervalSince1970) < 2
                }, "the guest's clock was set after the resume")

            // `vm stop` lifts the person's pause and asks the agent as for a running machine, which leaves Linux's
            // shutdown to the power button (ADR-0049 as ADR-0048 amends it).
            let mark = try environment.lastEvent(of: name)
            try environment.run(environment.cli, "vm", "pause", name)
            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.status(of: spec)?.state == .stopped
                })
            let asking = "stopping: Asking the guest agent to shut the guest down."
            let asked = try #require(try environment.event(asking, of: name, after: mark))
            #expect(try environment.event("stopping: Pressing the power button.", of: name, after: asked) != nil)
            #expect(try environment.event("could not shut the guest down", of: name, after: mark) == nil)
            #expect(try environment.event("Turning the paused machine off.", of: name, after: mark) == nil)
            #expect(try environment.status(of: spec)?.detail == nil, "turned off")
        }
    }
}
