import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// OSMATES_MACOS_IPSW: an IPSW file, or `latest` for the newest image this Mac supports.
extension IntegrationTests {
    @Suite(.enabled(if: IntegrationEnvironment.setting("OSMATES_MACOS_IPSW") != nil, "Set OSMATES_MACOS_IPSW."))
    struct MacOS {
        let environment = IntegrationEnvironment.current

        // Two hours for a create with `latest`, which downloads the image the first time, and half an hour after it.
        @Test(.timeLimit(.minutes(150)))
        func installsProvisionsAndRunsMacOS() async throws {
            let environment = try #require(environment)
            let ipsw = try #require(IntegrationEnvironment.setting("OSMATES_MACOS_IPSW"))
            let latest = ipsw == "latest"
            let name = "it-macos-\(UUID().uuidString.prefix(8).lowercased())"
            let user = Self.user
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let machine = try decoder.decode(
                MachineConfiguration.self,
                from: Data(
                    IntegrationEnvironment.run(
                        environment.cli,
                        ["vm", "create", name, "--image", "macos"] + (latest ? [] : ["--ipsw", ipsw])
                            + ["--user", user, "--password-stdin", "--remote-login", "--json"],
                        input: Self.password + "\n", timeout: .seconds(latest ? 7200 : 2700)
                    ).utf8))
            let bundle = MachineBundle(library: IntegrationTests.CloudImages.library, id: machine.id)
            let spec = machine.spec(in: bundle)
            defer { environment.remove(name) }
            // The machine joins the library once its install worker has exited (ADR-0063).
            #expect(environment.workers(of: machine.id).isEmpty, "the install worker outlived vm create")
            #expect(machine.operatingSystem == .macOS)
            #expect(machine.display == DisplaySpec(width: 2880, height: 1800, scale: 2), "made for a Retina screen")
            for file in [
                bundle.configuration, bundle.rootDisk, bundle.hardwareModel, bundle.auxiliaryStorage,
                bundle.machineIdentifier,
            ] {
                #expect(FileManager.default.fileExists(atPath: file.path), "missing \(file.lastPathComponent)")
            }
            #expect(!FileManager.default.fileExists(atPath: bundle.seed.path))

            try environment.run(environment.cli, "vm", "start", name)

            // The provisioned account logs in by itself, and the desktop's menu bar shows Finder.
            let loggedIn = try await environment.eventually(timeout: .seconds(600)) {
                try environment.screenText(of: name).contains("Finder")
            }
            #expect(loggedIn, "the desktop did not appear")

            let screen = MacScreen(
                machine: name, height: try #require(machine.display).height, environment: environment)
            try await screen.installsAgent(user: user, password: Self.password)

            // macOS, like Linux, lets only root listen on a vsock port below 1024, which keeps the agent's port.
            let bind = """
                use Socket; socket(S, 40, SOCK_STREAM, 0) or die; \
                print bind(S, pack("CCSLL", 12, 40, 0, 1022, 0xFFFFFFFF)) ? "bound" : "refused";
                """
            let probe = try environment.exec(name, ["perl", "-e", bind], options: ["--user", Self.user])
            #expect(String(decoding: probe.standardOutput, as: UTF8.self) == "refused")

            #expect(try environment.guestOutput(name, "sw_vers", "-productName") == "macOS")
            #expect(try environment.exec(name, ["id", "-un"], options: ["--user", Self.user]).exitCode == 0)
            // ADR-0056: Remote Login and the agent let `osmates ssh` in, with the host keys of the guest's sshd.
            #expect(try environment.osmatesSSH(name, "sw_vers -productName") == "macOS")
            #expect(try environment.exec(name, ["test", "-f", "/etc/ssh/ssh_host_ed25519_key.pub"]).exitCode == 0)
            environment.expectsNoDesktopOrArchitecture(in: name)
            let info = try #require(
                try decoder.decode(
                    MachineInfo.self, from: Data(environment.run(environment.cli, "vm", "info", name, "--json").utf8)
                ).agent?.guest)
            #expect(info.operatingSystem.hasPrefix("macOS "))
            #expect(info.addresses.contains { IPv4Address($0.address) != nil })

            // ADR-0040: an agent of another protocol is replaced with the app's, which OSMates Agent.pkg installs.
            if let variants = IntegrationEnvironment.agentVariants {
                let variant = variants.appending(path: "osmates-agent-macos-arm64")
                let old = try environment.variant(variant, for: .macOS)
                let new = try environment.appAgent(for: .macOS)
                let agent = "/Library/Application Support/OSMates/osmates-agent"
                let installs =
                    "grep -c 'Executing script \"postinstall\" in .*com.osmates.agent' /var/log/install.log || true"
                let before = try environment.guestOutput(name, "/bin/sh", "-c", installs)
                try environment.run(environment.cli, "vm", "copy", variant.path, "\(name):/private/tmp/agent-variant")
                let script = """
                    install -m 0755 /private/tmp/agent-variant '\(agent).tmp' && mv '\(agent).tmp' '\(agent)' \
                    && launchctl kickstart -k system/com.osmates.agent
                    """
                _ = try? environment.exec(name, ["/bin/sh", "-c", script])
                let installed = ContinuousClock.now
                #expect(
                    try await environment.eventually(timeout: .seconds(300)) {
                        try environment.showsUpdate(of: name, from: old, to: new)
                    }, "\((try? environment.events(of: name)) ?? [])")
                print("A macOS agent was updated in \(ContinuousClock.now - installed).")
                let digest = try environment.guestOutput(name, "shasum", "-a", "256", agent)
                #expect(digest.hasPrefix(try environment.guestAgent(for: .macOS).agentSHA256.hex))
                let after = try environment.guestOutput(name, "/bin/sh", "-c", installs)
                #expect((Int(after) ?? 0) > (Int(before) ?? 0), "postinstall ran \(before), then \(after) times")
                #expect(try !environment.screenText(of: name).contains("Background Items Added"))
            }

            // AG-03: a program streams 1 GiB both ways.
            let gibibyte = try environment.makeGibibyte(named: "\(name).gib")
            defer { try? FileManager.default.removeItem(at: gibibyte.url) }
            #expect(try environment.sha256(of: gibibyte.url, echoedBy: ["/bin/cat"], in: name) == gibibyte.sha256)

            // One canonical line under MAX_CANON (1024) (ADR-0066).
            let typed = SeededText.printable(count: 1000, seed: 3501)
            try environment.run(
                environment.cli, "vm", "type", name, "--method", "keys", "cat > /tmp/osmates-typed.txt\\n")
            let started = ContinuousClock.now
            try environment.run(environment.cli, "vm", "type", name, "--method", "keys", typed)
            print("macOS's Terminal took 1000 characters in \(ContinuousClock.now - started).")
            try environment.run(environment.cli, "vm", "key", name, "return", "ctrl+d")
            #expect(
                try await environment.eventually(timeout: .seconds(10)) {
                    try environment.guestOutput(name, "cat", "/tmp/osmates-typed.txt") == typed
                }, "Terminal's cat")

            // AG-06: text in any layout arrives through the signed-in user's clipboard, here in Terminal.
            try environment.run(environment.cli, "vm", "type", name, "--method", "paste", "echo Xin chào")
            #expect(try await environment.eventually { try environment.screenText(of: name).contains("Xin chào") })

            try await scrollsFinderAndSystemSettings(screen)

            // macOS does not tell whether its screen is locked, so nothing is typed until the caller says it is.
            func showsTerminal() throws -> Bool {
                try environment.screenText(of: name).contains("The install was successful")
            }
            try environment.run(environment.cli, "vm", "key", name, "ctrl+cmd+q")
            #expect(try await environment.eventually(timeout: .seconds(60)) { try !showsTerminal() }, "the lock screen")
            let unasked = try environment.run(environment.cli, "vm", "sign-in", name)
            #expect(unasked.hasPrefix("Unverified: Nothing was typed"), "\(unasked)")
            let asked = try environment.run(environment.cli, "vm", "sign-in", name, "--locked")
            #expect(asked.hasPrefix("Unverified: The password was typed"), "\(asked)")
            #expect(try await environment.eventually(timeout: .seconds(60)) { try showsTerminal() }, "the desktop")

            // ADR-0048: a Mac display takes a size at its density, which screenshots show pixel for pixel.
            let resized = try environment.run(environment.cli, "vm", "resize", name, "1600x1000")
            #expect(resized.hasPrefix("Verified: The display shows"), "\(resized)")
            let screenshot = environment.workDirectory.appending(path: "\(name).png")
            defer { try? FileManager.default.removeItem(at: screenshot) }
            try environment.run(environment.cli, "vm", "screenshot", name, "--output", screenshot.path)
            let image = try TestPattern.image(fromPNG: Data(contentsOf: screenshot))
            #expect(image.width == 1600 && image.height == 1000)

            // ADR-0048: the person's pause holds the guest for 30 seconds; its clock is set once it resumes.
            try environment.run(environment.cli, "vm", "pause", name)
            try await Task.sleep(for: .seconds(30))
            try environment.run(environment.cli, "vm", "resume", name)
            #expect(
                try await environment.eventually(timeout: .seconds(10)) {
                    let guestTime = try #require(Double(try environment.guestOutput(name, "date", "+%s")))
                    return abs(guestTime - Date.now.timeIntervalSince1970) < 2
                }, "the guest's clock after the resume")

            try await checksReadinessAndARevert(of: name, in: environment)

            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    try environment.status(of: spec)?.state == .stopped
                })
            // A snapshot keeps the auxiliary storage with the disk.
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "installed")
            let snapshots = try FileManager.default.contentsOfDirectory(
                at: bundle.snapshots, includingPropertiesForKeys: nil)
            #expect(
                snapshots.contains {
                    FileManager.default.fileExists(atPath: SnapshotFiles(url: $0).auxiliaryStorage.path)
                })
        }

        // ADR-0078: the start reports the guest's network and clock, and a revert to memory is connected again within
        // 15 s without a verdict of no internet on the way. Decision 2 moves macOS guests to a network of their
        // worker's own only once this passes.
        private func checksReadinessAndARevert(of name: String, in environment: IntegrationEnvironment) async throws {
            try await environment.stopsAndWaits(name)
            let started = try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            print("macOS started:\n\(started)")
            #expect(started.contains("Network: connected."), "\(started)")
            #expect(started.contains("Clock: set;"), "\(started)")
            let before = try addresses(of: name, in: environment)

            try environment.run(environment.cli, "snapshot", "create", name, "--name", "nw-warm", "--memory")
            let mark = try environment.lastEvent(of: name)
            try environment.run(environment.cli, "snapshot", "revert", name, "nw-warm")
            let reverted = ContinuousClock.now
            let connected = try await environment.eventually(timeout: .seconds(15)) {
                try environment.event("the guest's network: connected", of: name, after: mark) != nil
            }
            let events = try environment.events(of: name, after: mark)
            print(
                "macOS was connected \(ContinuousClock.now - reverted) after the revert; before \(before), now \(try addresses(of: name, in: environment))."
            )
            #expect(connected, "\(events)")
            #expect(!events.contains { $0.contains(/the guest's network: no (internet|name service)/) }, "\(events)")
            if VirtualizationNAT.path(for: .macOS) == .workerNetwork, let old = before.first {
                let new = try #require(try addresses(of: name, in: environment).first)
                #expect(new.split(separator: ".").prefix(3) != old.split(separator: ".").prefix(3), "\(old), \(new)")
            }
            try environment.run(environment.cli, "snapshot", "delete", name, "nw-warm")
        }

        private func addresses(of name: String, in environment: IntegrationEnvironment) throws -> [String] {
            (try environment.info(of: name).agent?.guest?.addresses ?? []).map(\.address).filter {
                IPv4Address($0) != nil
            }
        }

        static let user = "osmates"
        static let password = "osmates-test"
    }
}
