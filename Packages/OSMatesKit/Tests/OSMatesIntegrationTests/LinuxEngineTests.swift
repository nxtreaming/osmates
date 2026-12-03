import Foundation
import OSMatesDomain
import OSMatesPlatform
import Testing

// The agent suites also run on the engine with OSMATES_LINUX_ENGINE=hypervisor (ADR-0187).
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
            // Apple Virtualization's Secure Boot needs macOS 27 on the Mac (ADR-0221).
            #expect(facts.has.contains(.battery) && facts.lacks.first == .rosetta)
            #expect(Set(facts.lacks).isSubset(of: [.rosetta, .secureBoot]), "\(facts.lacks)")
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try environment.info(of: name).activity != nil
                },
                "the worker measures an engine machine")
            try checkTheEnginesDevices(of: name, image: image, environment)

            // The console script took effect at the first boot; from the second the kernel writes to the PL011.
            try await environment.stopsAndWaits(name)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            let consoles = try environment.guestOutput(name, "cat", "/proc/consoles")
            #expect(consoles.contains("ttyAMA0"), "\(consoles)")
            #expect(!consoles.contains("hvc0"), "\(consoles)")
            // The virtio console at hvc0, where systemd starts a getty as on Apple Virtualization (ADR-0223).
            #expect(try environment.guestOutput(name, "systemctl", "is-active", "serial-getty@hvc0") == "active")
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    let log = try String(contentsOf: bundle.serialLog, encoding: .utf8)
                    return log.components(separatedBy: "login:").count > 2
                }, "both gettys' prompts reach serial.log")

            try await checkSuspendAndMemorySnapshot(of: name, environment)
            try await environment.stopsAndWaits(name)
            try environment.run(environment.cli, "vm", "delete", name)
        }

        // Every machine an agent makes on the engine is muted.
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
                    "It runs on the OSMates engine, with the Mac's battery, back and forward mouse buttons, sound and "
                        + "snapshots with memory and suspend; without Rosetta and Secure Boot."),
                "\(info)")
            try checkTheEnginesSound(of: name, image: image, environment)
        }

        func checkTheEnginesDevices(of name: String, image: String, _ environment: IntegrationEnvironment) throws {
            let driver = try environment.exec(
                name, ["sh", "-c", "ls /sys/bus/virtio/drivers/vmw_vsock_virtio_transport | grep -c virtio"])
            #expect(driver.exitCode == 0, "the guest's vsock driver took no device: \(driver)")
            let present = try environment.guestOutput(
                name, "sh", "-c", "cat /sys/class/power_supply/BAT0/present 2>/dev/null || echo none")
            // BAT0's _STA is 0 on a Mac without a battery, and Linux makes no device for it (ADR-0050).
            #expect(present == (HostPowerSource().battery() == nil ? "none" : "1"), "BAT0 present: \(present)")
            try checkTheEnginesSound(of: name, image: image, environment)
            // BTN_SIDE and BTN_EXTRA: bits 19 and 20 of the fifth word, which Linux prints highest word first.
            let devices = try environment.guestOutput(name, "cat", "/proc/bus/input/devices")
            let mouse = devices.components(separatedBy: "\n\n").first { $0.contains("OSMates USB Mouse") }
            let keys = mouse?.split(separator: "\n").first { $0.hasPrefix("B: KEY=") }
            let words = keys.map { Array($0.dropFirst("B: KEY=".count).split(separator: " ").reversed()) } ?? []
            let buttons = words.count > 4 ? UInt64(words[4], radix: 16) ?? 0 : 0
            #expect(buttons >> 19 & 0b11 == 0b11, "the mouse: \(mouse ?? "none")")
        }

        // Fedora 44's cloud image has kernel-core and kernel-modules-core but not kernel-modules, which holds
        // snd-usb-audio (ADR-0144 point 10): there the engine's USB audio device is on the bus without a driver.
        static let imagesWithoutUSBAudio: Set = ["fedora-44"]

        func checkTheEnginesSound(of name: String, image: String, _ environment: IntegrationEnvironment) throws {
            let products = try environment.guestOutput(
                name, "sh", "-c", "cat /sys/bus/usb/devices/*/product 2>/dev/null || true")
            #expect(products.contains("OSMates Audio"), "\(products)")
            guard Self.imagesWithoutUSBAudio.contains(image) else {
                let cards = try environment.guestOutput(name, "cat", "/proc/asound/cards")
                #expect(cards.contains("OSMates Audio"), "\(cards)")
                return
            }
            let driver = try environment.exec(name, ["sh", "-c", "modinfo -n snd-usb-audio; rpm -q kernel-modules"])
            let said = String(decoding: driver.standardOutput + driver.standardError, as: UTF8.self)
            #expect(
                said.contains("not found") && said.contains("is not installed"),
                "\(image) has snd-usb-audio now, so its cards should list OSMates Audio: \(said)")
        }

        // A resume reaches the agent again through the socket device's transport reset.
        func checkSuspendAndMemorySnapshot(of name: String, _ environment: IntegrationEnvironment) async throws {
            let boot = try environment.guestOutput(name, "cat", "/proc/sys/kernel/random/boot_id")
            try environment.run(environment.cli, "vm", "suspend", name)
            #expect(try environment.info(of: name).status.state == .suspended)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            #expect(try environment.guestOutput(name, "cat", "/proc/sys/kernel/random/boot_id") == boot)

            try environment.run(environment.cli, "snapshot", "create", name, "--name", "engine-memory", "--memory")
            try environment.run(environment.cli, "vm", "exec", name, "--", "touch", "/root/after")
            try environment.run(environment.cli, "snapshot", "revert", name, "engine-memory")
            // The revert resumes the snapshot's memory in a new worker: the machine runs, and its agent comes back.
            #expect(
                try await environment.eventually(timeout: .seconds(120), every: .seconds(2)) {
                    (try? environment.exec(name, ["true"]).exitCode) == 0
                }, "the agent answers after the revert")
            #expect(try environment.info(of: name).status.state == .running)
            #expect(try environment.exec(name, ["test", "-e", "/root/after"]).exitCode == 1)
            #expect(try environment.guestOutput(name, "cat", "/proc/sys/kernel/random/boot_id") == boot)
        }
    }
}
