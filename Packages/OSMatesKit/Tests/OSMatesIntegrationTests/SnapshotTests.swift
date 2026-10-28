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
            try environment.run(environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G")
            defer { environment.remove(name) }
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
                [SnapshotDetails].self,
                from: Data(environment.run(environment.cli, "snapshot", "list", name, "--json").utf8)
            ).map(\.record).filter { $0.origin == .manual }
            #expect(listed.map(\.name) == ["warm", "cold"])
            #expect(listed.map(\.includesMemory) == [true, false])

            // ADR-0094: without an update a start saves nothing first, and the machine records the build that serves.
            try await environment.stopsAndWaits(name)
            try environment.run(environment.cli, "vm", "start", name)
            #expect(try guest("cat marker") == "before")
            struct Serving: Decodable {
                struct Service: Decodable { var build: AppBuild }
                var service: Service
            }
            let serving = try JSONDecoder().decode(
                Serving.self, from: Data(environment.run(environment.cli, "status", "--json").utf8))
            let info = try environment.info(of: name)
            let recorded = info.configuration?.lastBuild
            #expect(
                recorded?.signature == serving.service.build.signature
                    && recorded?.version == serving.service.build.version,
                "\(String(describing: recorded)), serving \(serving.service.build)")
            #expect(!info.snapshots.contains { $0.origin.kind == .beforeUpdate }, "\(info.snapshots.map(\.origin))")
        }

        // Virtualization.framework's save and restore are Apple's: reported, not gated (ADR-0064 point 23).
        @Test(
            .enabled(
                if: IntegrationEnvironment.setting("OSMATES_MEMORY_SNAPSHOT_LOOP") == "1",
                "Set OSMATES_MEMORY_SNAPSHOT_LOOP=1."), .timeLimit(.minutes(60)))
        func timesMemorySnapshotsInARow() async throws {
            let environment = try #require(environment)
            let name = "it-memory-loop-\(UUID().uuidString.prefix(8).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--image", "debian-13", "--memory", "8G", "--disk", "16G",
                "--display", "1280x800")
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent", "--no-window")
            func guest(_ command: String) throws -> String {
                try environment.guestOutput(name, "sh", "-c", command)
            }
            let boot = try guest("cat /proc/sys/kernel/random/boot_id")
            let filled = try guest("head -c 3G /dev/urandom > /dev/shm/fill && sha256sum /dev/shm/fill")
            let clock = ContinuousClock()
            var cycles: [[String: String]] = []
            for cycle in 1...10 {
                let since = Date.now
                let snapshot = "loop-\(cycle)"
                let saving = clock.now
                try environment.run(environment.cli, "snapshot", "create", name, "--name", snapshot, "--memory")
                let saved = clock.now - saving
                _ = try guest("echo after > /root/after-\(cycle) && sync")
                let reverting = clock.now
                try environment.run(environment.cli, "snapshot", "revert", name, snapshot)
                let reverted = clock.now - reverting
                var answered = Duration.zero
                #expect(
                    try await environment.eventually(timeout: .seconds(120)) {
                        let absent = try guest("test -e /root/after-\(cycle) && echo present || echo absent")
                        answered = clock.now - reverting
                        return absent == "absent"
                    }, "cycle \(cycle): the snapshot's disk")
                #expect(try guest("cat /proc/sys/kernel/random/boot_id") == boot, "cycle \(cycle): resumed, not booted")
                try environment.run(environment.cli, "snapshot", "delete", name, snapshot)
                let lines = (try? environment.workersLog(of: name, since: since)) ?? []
                let framework = lines.filter {
                    $0.contains("The framework saved") || $0.contains("The framework restored")
                }
                cycles.append([
                    "snapshot": "\(saved)", "revert": "\(reverted)", "agent": "\(answered)",
                    "framework": framework.joined(separator: " | "),
                ])
                print(
                    "Virtualization.framework cycle \(cycle): snapshot \(saved), revert \(reverted), agent \(answered); "
                        + "\(framework.joined(separator: " | "))")
            }
            #expect(try guest("sha256sum /dev/shm/fill") == filled, "the memory's data across 10 reverts")
            if let data = try? JSONSerialization.data(withJSONObject: cycles, options: [.prettyPrinted, .sortedKeys]) {
                Attachment.record(data, named: "virtualization-memory-loop.json")
            }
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
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "start", name)
            _ = try environment.guestOutput(name, "sh", "-c", "echo before > /root/marker && sync")

            try environment.run(environment.cli, "vm", "pause", name)
            try environment.takesAPausedSnapshot(of: name, named: "held")
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "held-memory", "--memory")

            #expect(try environment.status(of: spec)?.state == .paused)
            let listed = try decoder.decode(
                [SnapshotDetails].self,
                from: Data(environment.run(environment.cli, "snapshot", "list", name, "--json").utf8)
            ).map(\.record)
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

        func listed(_ name: String, in environment: IntegrationEnvironment) throws -> [SnapshotRecord] {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(
                [SnapshotDetails].self,
                from: Data(environment.run(environment.cli, "snapshot", "list", name, "--json").utf8)
            ).map(\.record)
        }

        func memoryInGuest(_ name: String, in environment: IntegrationEnvironment) throws -> UInt64 {
            let kilobytes = try environment.guestOutput(name, "sh", "-c", "awk '/MemTotal/ {print $2}' /proc/meminfo")
            return (UInt64(kilobytes) ?? 0) << 10
        }

        // ADR-0079: a running machine's snapshot keeps its screen at the display's size.
        @Test(.timeLimit(.minutes(15)))
        func keepsTheScreenAtTheDisplaysSize() async throws {
            let environment = try #require(environment)
            let name = "it-screen-\(UUID().uuidString.prefix(8).lowercased())"
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let machine = try decoder.decode(
                MachineConfiguration.self,
                from: Data(
                    environment.run(
                        environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--display",
                        "1280x800", "--json"
                    ).utf8))
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")

            try environment.run(environment.cli, "snapshot", "create", name, "--name", "seen")

            let snapshot = try #require(try listed(name, in: environment).first)
            let bundle = MachineBundle(library: IntegrationTests.CloudImages.library, id: machine.id)
            let png = try Data(contentsOf: bundle.snapshot(snapshot.id).screen)
            // The width and height of a PNG's IHDR chunk.
            let width = png[16..<20].reduce(0) { $0 << 8 | Int($1) }
            let height = png[20..<24].reduce(0) { $0 << 8 | Int($1) }
            #expect(width == 1280 && height == 800)
        }

        @Test(.timeLimit(.minutes(15)))
        func takesASnapshotBeforeRevertingAndKeepsAsThePolicySays() async throws {
            let environment = try #require(environment)
            let name = "it-before-\(UUID().uuidString.prefix(8).lowercased())"
            try environment.run(environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G")
            defer { environment.remove(name) }
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "a")
            try environment.run(environment.cli, "snapshot", "auto", name, "--keep", "1")

            let reverted = try environment.run(environment.cli, "snapshot", "revert", name, "a")
            try environment.run(environment.cli, "snapshot", "revert", name, "a")

            #expect(reverted.contains("Before reverting to a"), "\(reverted)")
            #expect(try listed(name, in: environment).map(\.name) == ["a", "Before reverting to a"])
            #expect(throws: (any Error).self, "a name in use") {
                try environment.run(environment.cli, "snapshot", "create", name, "--name", "a")
            }
            #expect(throws: (any Error).self, "a name two automatic snapshots share") {
                try environment.run(environment.cli, "snapshot", "auto", name, "--keep", "5")
                try environment.run(environment.cli, "snapshot", "revert", name, "a")
                try environment.run(environment.cli, "snapshot", "revert", name, "Before reverting to a")
            }
        }

        // A memory snapshot brings back the memory it was saved with; a disk-only one keeps today's.
        @Test(.timeLimit(.minutes(20)))
        func memoryRevertPutsMemoryBackAndDiskRevertKeepsIt() async throws {
            let environment = try #require(environment)
            let name = "it-memory-\(UUID().uuidString.prefix(8).lowercased())"
            try environment.run(environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G")
            defer { environment.remove(name) }
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "cold")
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "warm", "--memory")
            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    (try? environment.run(environment.cli, "vm", "set", name, "--memory", "3G")) != nil
                })

            try environment.run(environment.cli, "snapshot", "revert", name, "warm")
            #expect(try memoryInGuest(name, in: environment) <= 2 << 30)

            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    (try? environment.run(environment.cli, "vm", "set", name, "--memory", "3G")) != nil
                })
            try environment.run(environment.cli, "snapshot", "revert", name, "cold")
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            #expect(try memoryInGuest(name, in: environment) > 2 << 30)
        }
    }
}
