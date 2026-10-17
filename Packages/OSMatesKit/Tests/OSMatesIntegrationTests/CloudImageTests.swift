import Foundation
import OSMatesDomain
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
                #expect(try environment.guestOutput(name, "systemctl", "is-active", "osmates-agent") == "active")
                if boot == 1, let address {
                    #expect(try environment.ssh(address, user: "osmates", key: key, "id -un") == "osmates")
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
            }
            // The engine creates these on the first boot.
            #expect(FileManager.default.fileExists(atPath: bundle.machineIdentifier.path))
            #expect(FileManager.default.fileExists(atPath: bundle.variableStore.path))

            try environment.run(environment.cli, "vm", "delete", name)
            #expect(!FileManager.default.fileExists(atPath: bundle.url.path))
            #expect(try environment.status(of: spec) == nil)
        }
    }
}
