import Foundation
import OSMatesDomain
import OSMatesStorage
import Testing

extension IntegrationTests {
    @Suite struct CloudImages {
        let environment = IntegrationEnvironment.current
        static let library = URL.applicationSupportDirectory.appending(
            path: "OSMates/Machines", directoryHint: .isDirectory)

        // The first run downloads every image, about 1.7 GB.
        @Test(.timeLimit(.minutes(60)), arguments: GuestImage.catalog.map(\.id))
        func createsBootsAndDeletesAMachine(from image: String) async throws {
            let environment = try #require(environment)
            let name = "it-\(image.prefix { $0 != "-" })-\(UUID().uuidString.prefix(8).lowercased())"
            let key = try environment.makeSSHKey(named: name)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let machine = try decoder.decode(
                MachineConfiguration.self,
                from: Data(
                    environment.run(
                        environment.cli, "vm", "create", name, "--image", image, "--memory", "2G", "--disk", "8G",
                        "--user", "osmates", "--ssh-key", key.appendingPathExtension("pub").path, "--json",
                        timeout: .seconds(2700)
                    )
                    .utf8))
            let bundle = MachineBundle(library: Self.library, id: machine.id)
            let spec = machine.spec(in: bundle)
            defer { environment.remove(name) }

            #expect(machine.name == name && machine.source?.image == image)
            for file in [bundle.configuration, bundle.rootDisk, bundle.seed] {
                #expect(FileManager.default.fileExists(atPath: file.path), "missing \(file.lastPathComponent)")
            }
            #expect(try environment.status(of: spec)?.state == .stopped)

            for boot in 1...2 {
                try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
                let info = try #require(
                    try decoder.decode(
                        MachineInfo.self,
                        from: Data(environment.run(environment.cli, "vm", "info", name, "--json").utf8)
                    ).agent?.guest)
                let address = info.addresses.map(\.address).first { $0.hasPrefix("192.168.") }
                #expect(address != nil, "boot \(boot) has no address: \(info)")
                // Virtualization.framework runs the machine in a process the worker cannot measure (ADR-0076).
                #expect(try environment.info(of: name).activity == nil)
                #expect(try environment.guestOutput(name, "systemctl", "is-active", "osmates-agent") == "active")
                if boot == 1, let address {
                    #expect(try environment.ssh(address, user: "osmates", key: key, "id -un") == "osmates")
                    try checkSSH(to: machine, as: "osmates", from: image, in: environment)
                } else if boot == 2 {
                    #expect(try environment.osmatesSSHDirectly(name, "id -un") == "osmates")
                }
                // WG-08: until LX-05 (ADR-0058).
                if boot == 1 {
                    let elements = environment.failure(["vm", "elements", name])
                    #expect(
                        elements?.contains("the agent cannot read the accessibility tree in Linux guests") == true,
                        "\(elements ?? "it read the elements")")
                }
                // FX-18: Linux's agent leaves the shutdown to the power button, which is no failure (ADR-0049).
                let mark = try environment.lastEvent(of: name)
                try environment.run(environment.cli, "vm", "stop", name)
                #expect(
                    try await environment.eventually(timeout: .seconds(60)) {
                        try environment.status(of: spec)?.state == .stopped
                    })
                #expect(try environment.event("stopping: Pressing the power button.", of: name, after: mark) != nil)
                #expect(try environment.event("could not shut the guest down", of: name, after: mark) == nil)
                #expect(try environment.status(of: spec)?.detail == nil, "turned off")
                // What the disk takes, on Virtualization.framework too (ADR-0075).
                if boot == 1 {
                    let disk = try #require(try environment.info(of: name).disk)
                    #expect(
                        disk.size == machine.diskSize && disk.allocated > 0 && disk.allocated < disk.size, "\(disk)")
                }
            }
            // The engine creates these on the first boot.
            #expect(FileManager.default.fileExists(atPath: bundle.machineIdentifier.path))
            #expect(FileManager.default.fileExists(atPath: bundle.variableStore.path))
            if image.hasPrefix("fedora") {
                try checkSSHToAClone(of: name, in: environment)
            }

            try environment.run(environment.cli, "vm", "delete", name)
            #expect(!FileManager.default.fileExists(atPath: bundle.url.path))
            #expect(try environment.status(of: spec) == nil)
            // ADR-0056: the key, the pin and the Host go as the delete returns; the bundle may wait in the trash.
            let trash = Self.library.appending(path: LibraryTrash.folderName, directoryHint: .isDirectory)
            let trashed =
                (try? FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil)) ?? []
            #expect(
                trashed.allSatisfy { !FileManager.default.fileExists(atPath: MachineBundle(url: $0).sshFolder.path) })
            #expect(try !environment.run(environment.cli, "ssh-config").contains(name))
            #expect(throws: CommandFailure.self) { try environment.osmatesSSH(name, "true") }
        }

        // ADR-0056: `osmates ssh`, ssh through the Include, the pinned host key, which a wrong one fails, and the
        // machine's key authorized once.
        func checkSSH(
            to machine: MachineConfiguration, as user: String, from image: String,
            in environment: IntegrationEnvironment
        ) throws {
            let name = machine.name
            let bundle = MachineBundle(library: Self.library, id: machine.id)
            let alias = machine.id.description.lowercased()
            #expect(try environment.osmatesSSHDirectly(name, "id -un") == user)
            let hostKey = try environment.guestOutput(name, "cat", "/etc/ssh/ssh_host_ed25519_key.pub")
            let pinned = try String(contentsOf: bundle.sshKnownHosts, encoding: .utf8)
            #expect(pinned.contains("\(alias) \(hostKey.split(separator: " ").prefix(2).joined(separator: " "))\n"))
            #expect(try environment.sshThroughInclude("\(name).osmates", "id -un") == user)
            let listing = try environment.run(environment.cli, "ssh-config")
            if listing.contains("\(name), \(name).osmates") {
                #expect(try environment.sshThroughInclude(name, "id -un") == user, "the bare name")
            } else {
                print("Skipped ssh \(name): osmatesd withholds the bare name.\n\(listing)")
            }

            let other = environment.workDirectory.appending(path: "\(name).known_hosts")
            defer { try? FileManager.default.removeItem(at: other) }
            try "\(alias) ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKx486SkxSYQRKNGegDs5OqhOs+OOcmWmQpF7H7BG5ql\n".write(
                to: other, atomically: true, encoding: .utf8)
            #expect {
                _ = try environment.sshThroughInclude(
                    "\(name).osmates", "true", options: ["-o", "UserKnownHostsFile=\(other.path)"])
            } throws: { error in
                let failure = error as? CommandFailure
                return failure?.status == 255 && failure?.output.contains("Host key verification failed") == true
            }

            let keys = try environment.guestOutput(
                name, "/bin/sh", "-c", "grep -c ' osmates \(name)$' /home/\(user)/.ssh/authorized_keys")
            #expect(keys == "1", "the machine's key is added once")
            if image.hasPrefix("fedora") {
                let label = try environment.guestOutput(name, "stat", "-c", "%C", "/home/\(user)/.ssh/authorized_keys")
                #expect(label.contains("ssh_home_t"), "\(label)")
            }
        }

        // Fedora's agent answers before cloud-init's network stage, whose ssh module replaces the host keys a clone's
        // disk carries; the pin is of the new keys (ADR-0056).
        func checkSSHToAClone(of name: String, in environment: IntegrationEnvironment) throws {
            let clone = "\(name)-clone"
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let copy = try decoder.decode(
                MachineConfiguration.self,
                from: Data(environment.run(environment.cli, "vm", "clone", name, clone, "--json").utf8))
            defer { environment.remove(clone) }
            try environment.run(environment.cli, "vm", "start", clone, "--wait", "agent")

            #expect(try environment.osmatesSSHDirectly(clone, "id -un") == "osmates")
            let hostKey = try environment.guestOutput(clone, "cat", "/etc/ssh/ssh_host_ed25519_key.pub")
            let pinned = try String(
                contentsOf: MachineBundle(library: Self.library, id: copy.id).sshKnownHosts, encoding: .utf8)
            #expect(pinned.contains(hostKey.split(separator: " ").prefix(2).joined(separator: " ")))
            #expect(try environment.osmatesSSHDirectly(clone, "id -un") == "osmates", "the pin holds")
        }

        // A machine made without the person's key is reached with its own; renewal, another account and a clone
        // (ADR-0056).
        @Test(.timeLimit(.minutes(30)))
        func reachesAMachineMadeWithoutAKey() async throws {
            let environment = try #require(environment)
            let name = "it-nokey-\(UUID().uuidString.prefix(8).lowercased())"
            let clone = "\(name)-clone"
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let machine = try decoder.decode(
                MachineConfiguration.self,
                from: Data(
                    environment.run(
                        environment.cli, "vm", "create", name, "--image", "debian-13", "--memory", "2G", "--disk", "8G",
                        "--user", "osmates", "--json", timeout: .seconds(2700)
                    ).utf8))
            defer {
                environment.remove(clone)
                environment.remove(name)
            }
            let bundle = MachineBundle(library: Self.library, id: machine.id)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            // cloud-init leaves an empty authorized_keys when it is given no key.
            let before = try environment.guestOutput(
                name, "/bin/sh", "-c", "cat /home/osmates/.ssh/authorized_keys 2>/dev/null | grep -c . || true")
            #expect(before == "0", "cloud-init authorized no key")

            #expect(try environment.osmatesSSHDirectly(name, "true") == "")
            #expect(try environment.sshThroughInclude("\(name).osmates", "true") == "")
            let authorized = try environment.guestOutput(name, "cat", "/home/osmates/.ssh/authorized_keys")
            #expect(authorized.split(separator: "\n").count == 1 && authorized.hasSuffix(" osmates \(name)"))

            _ = try environment.guestOutput(name, "useradd", "-m", "other")
            #expect(try environment.osmatesSSHDirectly(name, user: "other", "id -un") == "other")
            #expect(try environment.sshThroughInclude("other@\(name).osmates", "id -un") == "other")

            let pinned = try String(contentsOf: bundle.sshKnownHosts, encoding: .utf8)
            _ = try environment.guestOutput(
                name, "/bin/sh", "-c", "rm -f /etc/ssh/ssh_host_* && ssh-keygen -A && systemctl restart ssh")
            #expect {
                _ = try environment.osmatesSSH(name, "true")
            } throws: { error in
                (error as? CommandFailure)?.output.contains("--renew-host-key") == true
            }
            #expect(try String(contentsOf: bundle.sshKnownHosts, encoding: .utf8) == pinned)
            #expect(try environment.osmatesSSHDirectly(name, renewingHostKey: true, "true") == "")
            let renewed = try environment.guestOutput(name, "cat", "/etc/ssh/ssh_host_ed25519_key.pub")
            #expect(
                try String(contentsOf: bundle.sshKnownHosts, encoding: .utf8)
                    .contains(renewed.split(separator: " ").prefix(2).joined(separator: " ")))

            let copy = try decoder.decode(
                MachineConfiguration.self,
                from: Data(environment.run(environment.cli, "vm", "clone", name, clone, "--json").utf8))
            try environment.run(environment.cli, "vm", "start", clone, "--wait", "agent")
            #expect(try environment.osmatesSSHDirectly(clone, "true") == "")
            let cloned = MachineBundle(library: Self.library, id: copy.id)
            #expect(try Data(contentsOf: cloned.sshIdentity) != Data(contentsOf: bundle.sshIdentity))
            #expect(try Data(contentsOf: cloned.sshKnownHosts) != Data(contentsOf: bundle.sshKnownHosts))
            #expect(
                try String(contentsOf: bundle.sshKnownHosts, encoding: .utf8)
                    .contains(renewed.split(separator: " ").prefix(2).joined(separator: " ")),
                "the source's pin is as it was")
        }
    }
}
