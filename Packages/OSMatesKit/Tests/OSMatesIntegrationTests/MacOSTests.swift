import Foundation
import OSMatesDomain
import Testing
import Vision

// Installs macOS from an IPSW file, which takes several minutes: set OSMATES_MACOS_IPSW to run it.
extension IntegrationTests {
    @Suite(.enabled(if: ProcessInfo.processInfo.environment["OSMATES_MACOS_IPSW"] != nil, "Set OSMATES_MACOS_IPSW."))
    struct MacOS {
        let environment = IntegrationEnvironment.current

        @Test(.timeLimit(.minutes(60)))
        func installsProvisionsAndRunsMacOS() async throws {
            let environment = try #require(environment)
            let ipsw = try #require(ProcessInfo.processInfo.environment["OSMATES_MACOS_IPSW"])
            let name = "it-macos-\(UUID().uuidString.prefix(8).lowercased())"
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let machine = try decoder.decode(
                MachineConfiguration.self,
                from: Data(
                    IntegrationEnvironment.run(
                        environment.cli,
                        ["vm", "create", name, "--image", "macos", "--ipsw", ipsw, "--password-stdin", "--json"],
                        input: "osmates-test\n"
                    ).utf8))
            let bundle = MachineBundle(library: IntegrationTests.CloudImages.library, id: machine.id)
            let spec = machine.spec(in: bundle)
            defer {
                environment.stop(spec)
                _ = try? environment.run(environment.cli, "vm", "delete", name)
            }
            #expect(machine.operatingSystem == .macOS)
            for file in [
                bundle.configuration, bundle.rootDisk, bundle.hardwareModel, bundle.auxiliaryStorage,
                bundle.machineIdentifier,
            ] {
                #expect(FileManager.default.fileExists(atPath: file.path), "missing \(file.lastPathComponent)")
            }
            #expect(!FileManager.default.fileExists(atPath: bundle.seed.path))

            try environment.run(environment.cli, "vm", "start", name)
            // Without a guest agent, guest requests fail at once.
            let asked = ContinuousClock.now
            #expect(throws: CommandFailure.self) { try environment.exec(name, ["true"]) }
            #expect(ContinuousClock.now - asked < .seconds(10))

            // The provisioned account logs in by itself, and the desktop's menu bar shows Finder.
            let screenshot = environment.workDirectory.appending(path: "\(name).png")
            defer { try? FileManager.default.removeItem(at: screenshot) }
            let loggedIn = try await environment.eventually(timeout: .seconds(600)) {
                try environment.run(environment.cli, "vm", "screenshot", name, "--output", screenshot.path)
                return try Self.text(in: screenshot).contains("Finder")
            }
            #expect(loggedIn, "the desktop did not appear")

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

        static func text(in image: URL) throws -> String {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            try VNImageRequestHandler(url: image).perform([request])
            return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
        }
    }
}
