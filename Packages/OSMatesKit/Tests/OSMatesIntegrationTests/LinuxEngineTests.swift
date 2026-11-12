import Foundation
import OSMatesDomain
import OSMatesPlatform
import Testing

// A Linux machine from a cloud image on OSMates' own engine, chosen at its creation (ADR-0187): its agent answers over
// the engine's socket device, its kernel writes to the PL011, it sees the Mac's battery and OSMates Audio, and it
// suspends, snapshots its memory and clones as on Virtualization.framework. The agent suites run on it as well with
// OSMATES_LINUX_ENGINE=hypervisor.
extension IntegrationTests {
    @Suite(.serialized) struct LinuxOnTheEngine {
        let environment = IntegrationEnvironment.current
        static let library = URL.applicationSupportDirectory.appending(
            path: "OSMates/Machines", directoryHint: .isDirectory)

        @Test(.timeLimit(.minutes(40)), arguments: ["debian-13", "ubuntu-26.04", "fedora-44"])
        func createsAndRunsACloudImage(from image: String) async throws {
            let environment = try #require(environment)
            let name = "it-engine-\(image.prefix { $0 != "-" })-\(UUID().uuidString.prefix(6).lowercased())"
            let machine = try PublishedJSON.decoder().decode(
                MachineDetails.self,
                from: Data(
                    environment.run(
                        environment.cli, "vm", "create", name, "--image", image, "--engine", "hypervisor",
                        "--memory", "2G", "--disk", "8G", "--user", "osmates", "--json", timeout: .seconds(2700)
                    ).utf8))
            defer { environment.remove(name) }
            let bundle = MachineBundle(library: Self.library, id: machine.id)
            #expect(machine.engine == .hypervisor && machine.secureBoot == nil)
            for file in [bundle.firmwareCode, bundle.variableStore, bundle.seed, bundle.rootDisk] {
                #expect(FileManager.default.fileExists(atPath: file.path), "missing \(file.lastPathComponent)")
            }
            #expect(try environment.stored(name).chosenEngine == .hypervisor)

            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            #expect(try environment.guestOutput(name, "systemctl", "is-active", "osmates-agent") == "active")
            let facts = try #require(try environment.info(of: name).engine)
            #expect(facts.engine == .hypervisor)
            #expect(facts.has.contains(.battery) && facts.lacks == [.rosetta, .secureBoot, .acceleratedGraphics])
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try environment.info(of: name).activity != nil
                },
                "the worker measures an engine machine")
            try checkTheEnginesDevices(of: name, environment)

            // The console script took effect at the first boot; from the second the kernel writes to the PL011.
            try await environment.stopsAndWaits(name)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            let consoles = try environment.guestOutput(name, "cat", "/proc/consoles")
            #expect(consoles.contains("ttyAMA0"), "\(consoles)")
            #expect(!consoles.contains("hvc0"), "\(consoles)")

            try await checkSuspendAndMemorySnapshot(of: name, environment)
            try await environment.stopsAndWaits(name)
            try environment.run(environment.cli, "vm", "delete", name)
        }

        // An agent's session makes each server on the engine with vm_create's engine, muted as every agent's machine
        // on the engine is, and vm_info names the engine; the agent answers there.
        @Test(.timeLimit(.minutes(40)), arguments: ["debian-13", "ubuntu-26.04", "fedora-44"])
        func createsACloudImageThroughMCP(from image: String) async throws {
            let environment = try #require(environment)
            try environment.allowAgentsToMakeMachines()
            let name = "it-mcp-engine-\(image.prefix { $0 != "-" })-\(UUID().uuidString.prefix(6).lowercased())"
            let session = try MCPSession(environment: environment, machine: name, allowing: false)
            defer {
                session.close()
                environment.remove(name)
            }
            func call(_ tool: String, _ arguments: [String: Any]) throws -> String {
                let result = try session.call(tool, arguments)
                var text = MCPSession.text(of: result)
                if let job = (result["structuredContent"] as? [String: Any])?["job"] as? String {
                    for _ in 0..<90 where text.contains("is still running") {
                        text = MCPSession.text(of: try session.call("job_status", ["job": job, "wait_seconds": 30]))
                    }
                }
                return text
            }

            let created = try call(
                "vm_create",
                [
                    "name": name, "image": image, "engine": "hypervisor", "memory_gib": 2, "disk_gib": 8,
                    "wait_seconds": 30,
                ])
            #expect(created.contains(name), "\(created)")
            let stored = try environment.stored(name)
            #expect(stored.chosenEngine == .hypervisor && stored.secureBoot == nil)
            #expect(
                stored.sound == SoundSettings(muted: true, microphone: false), "\(String(describing: stored.sound))")

            _ = try call("vm_start", ["name": name, "wait_for": "agent", "wait_seconds": 30])
            #expect(
                try await environment.eventually(timeout: .seconds(300), every: .seconds(5)) {
                    try call("vm_exec", ["vm": name, "argv": ["uname", "-m"]]).contains("aarch64")
                }, "the agent answers on the engine")
            let info = try call("vm_info", ["vm": name])
            #expect(
                info.contains(
                    "It runs on OSMates' own engine, with the Mac's battery, back and forward mouse buttons, sound and "
                        + "snapshots with memory and suspend; without Rosetta, Secure Boot and 3D acceleration."),
                "\(info)")
            #expect(try environment.guestOutput(name, "cat", "/proc/asound/cards").contains("OSMates Audio"))
        }

        // The vsock driver bound the engine's device, the battery reads the Mac's, the sound card is OSMates Audio, and
        // the mouse has back and forward buttons.
        func checkTheEnginesDevices(of name: String, _ environment: IntegrationEnvironment) throws {
            let driver = try environment.exec(
                name, ["sh", "-c", "ls /sys/bus/virtio/drivers/vmw_vsock_virtio_transport | grep -c virtio"])
            #expect(driver.exitCode == 0, "the guest's vsock driver took no device: \(driver)")
            let present = try environment.guestOutput(
                name, "sh", "-c", "cat /sys/class/power_supply/BAT0/present 2>/dev/null || echo none")
            #expect(present == (HostPowerSource().battery() == nil ? "0" : "1"), "BAT0 present: \(present)")
            let cards = try environment.guestOutput(name, "cat", "/proc/asound/cards")
            #expect(cards.contains("OSMates Audio"), "\(cards)")
            // BTN_SIDE and BTN_EXTRA, 0x113 and 0x114: bits 19 and 20 of the KEY bitmap's fifth 64-bit word, which
            // Linux prints from the highest word down.
            let devices = try environment.guestOutput(name, "cat", "/proc/bus/input/devices")
            let mouse = devices.components(separatedBy: "\n\n").first { $0.contains("OSMates USB Mouse") }
            let keys = mouse?.split(separator: "\n").first { $0.hasPrefix("B: KEY=") }
            let words = keys.map { Array($0.dropFirst("B: KEY=".count).split(separator: " ").reversed()) } ?? []
            let buttons = words.count > 4 ? UInt64(words[4], radix: 16) ?? 0 : 0
            #expect(buttons >> 19 & 0b11 == 0b11, "the mouse: \(mouse ?? "none")")
        }

        // A suspend resumes the same boot through the socket device's transport reset, and a snapshot with memory
        // reverts to it.
        func checkSuspendAndMemorySnapshot(of name: String, _ environment: IntegrationEnvironment) async throws {
            let boot = try environment.guestOutput(name, "cat", "/proc/sys/kernel/random/boot_id")
            try environment.run(environment.cli, "vm", "suspend", name)
            #expect(try environment.info(of: name).status.state == .suspended)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            #expect(try environment.guestOutput(name, "cat", "/proc/sys/kernel/random/boot_id") == boot)

            try environment.run(environment.cli, "snapshot", "create", name, "--name", "engine-memory", "--memory")
            try environment.run(environment.cli, "vm", "exec", name, "--", "touch", "/root/after")
            try environment.run(environment.cli, "snapshot", "revert", name, "engine-memory")
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            #expect(try environment.exec(name, ["test", "-e", "/root/after"]).exitCode == 1)
            #expect(try environment.guestOutput(name, "cat", "/proc/sys/kernel/random/boot_id") == boot)
        }
    }
}
