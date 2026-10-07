import Foundation
import OSMatesDomain
import Testing

/// Machines in the library, made from a vendor cloud image (ADR-0014, ADR-0015): the CLI creates a machine from
/// each image in the catalog, which boots with UEFI, runs cloud-init from its seed and reports that it is ready on every boot. The
/// first run downloads the image into the image cache.
extension IntegrationTests {
    @Suite struct CloudImages {
        let environment = IntegrationEnvironment.current
        static let library = URL.applicationSupportDirectory.appending(
            path: "OSMates/Machines", directoryHint: .isDirectory)

        /// Every image in the catalog. The first run downloads each one, about 1.7 GB in all.
        @Test(.timeLimit(.minutes(60)), arguments: GuestImage.catalog.map(\.id))
        func createsBootsAndDeletesAMachine(from image: String) async throws {
            let environment = try #require(environment)
            let name = "it-\(image.prefix { $0 != "-" })-\(UUID().uuidString.prefix(8).lowercased())"
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let machine = try decoder.decode(
                MachineConfiguration.self,
                from: Data(
                    environment.run(
                        environment.cli, "vm", "create", name, "--image", image, "--memory", "2G", "--disk", "8G",
                        "--json"
                    )
                    .utf8))
            let bundle = MachineBundle(library: Self.library, id: machine.id)
            let spec = machine.spec(in: bundle)
            defer {
                environment.stop(spec)
                _ = try? environment.run(environment.cli, "vm", "delete", name)
            }

            #expect(machine.name == name && machine.source?.image == image)
            for file in [bundle.configuration, bundle.rootDisk, bundle.seed] {
                #expect(FileManager.default.fileExists(atPath: file.path), "missing \(file.lastPathComponent)")
            }
            #expect(try environment.status(of: spec)?.state == .stopped)

            for boot in 1...2 {
                try environment.run(environment.cli, "vm", "start", name)
                let ready = try await environment.waitForConsole(
                    spec, containing: CloudInitSeed.readyMarker, timeout: .seconds(120))
                #expect(ready?.contains("192.168.") == true, "boot \(boot) did not report ready with an address")
                try environment.run(environment.cli, "vm", "stop", name)
                #expect(
                    try await environment.eventually(timeout: .seconds(60)) {
                        try environment.status(of: spec)?.state == .stopped
                    })
            }
            // The engine created the machine's identity on the first boot and kept it.
            #expect(FileManager.default.fileExists(atPath: bundle.machineIdentifier.path))
            #expect(FileManager.default.fileExists(atPath: bundle.variableStore.path))

            try environment.run(environment.cli, "vm", "delete", name)
            #expect(!FileManager.default.fileExists(atPath: bundle.url.path))
            #expect(try environment.status(of: spec) == nil)
        }
    }
}
