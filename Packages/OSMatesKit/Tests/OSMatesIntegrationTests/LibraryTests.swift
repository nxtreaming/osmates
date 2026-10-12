import Foundation
import ImageIO
import OSMatesDomain
import OSMatesTesting
import Testing

// Creations, handed files and thumbnails against the signed build (ADR-0047).
extension IntegrationTests {
    @Suite struct Library {
        let environment = IntegrationEnvironment.current
        static let images = URL.cachesDirectory.appending(path: "OSMates/Images", directoryHint: .isDirectory)
        static let downloads = URL.downloadsDirectory

        func listing(_ environment: IntegrationEnvironment) throws -> LibraryListing {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(
                LibraryListing.self, from: Data(environment.run(environment.cli, "vm", "list", "--json").utf8))
        }

        func creation(_ name: String, in environment: IntegrationEnvironment) throws -> CreationStatus? {
            try listing(environment).creations.first { $0.name == name }
        }

        func received(_ name: String, in environment: IntegrationEnvironment) throws -> UInt64? {
            guard case .inProgress(.downloading(let received, _), _)? = try creation(name, in: environment)?.state
            else {
                return nil
            }
            return received
        }

        // A `vm create` that runs while the test looks at its creation.
        func startCreating(_ arguments: [String], input: String? = nil, in environment: IntegrationEnvironment) throws
            -> Process
        {
            let process = Process()
            process.executableURL = environment.cli
            process.arguments = ["vm", "create"] + arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = Pipe()
            let standardInput = Pipe()
            process.standardInput = standardInput
            try process.run()
            if let input {
                standardInput.fileHandleForWriting.write(Data(input.utf8))
            }
            try standardInput.fileHandleForWriting.close()
            return process
        }

        // What a `vm create` that ended said, for a creation that never showed.
        func refusal(of process: Process) -> String {
            guard !process.isRunning, let error = process.standardError as? Pipe else { return "" }
            return String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }

        // The image's cache entries and its partial downloads go, so that a creation downloads it; other images'
        // stay.
        func forget(_ image: String) {
            let entries =
                (try? FileManager.default.contentsOfDirectory(at: Self.images, includingPropertiesForKeys: nil)) ?? []
            for entry in entries {
                guard let record = try? Data(contentsOf: entry.appending(path: "image.json")),
                    String(decoding: record, as: UTF8.self).contains("\"image\":\"\(image)\"")
                else { continue }
                try? FileManager.default.removeItem(at: entry)
            }
            for entry in entries
            where entry.pathExtension == "download" && entry.lastPathComponent.hasPrefix("\(image)-") {
                try? FileManager.default.removeItem(at: entry)
            }
        }

        func privacyRequests(since start: Date, in environment: IntegrationEnvironment) throws -> [String] {
            let log = try IntegrationEnvironment.run(
                URL(filePath: "/usr/bin/log"), PrivacyLog.showArguments(since: start))
            return PrivacyLog.requests(in: log)
        }

        // The ADR-0002 canary: osmatesd reads a file in Downloads, and one on another volume, through the descriptor
        // the CLI hands it, and macOS asks neither it nor a worker. A copy that waits on a question fails the 30
        // seconds each copy has.
        @Test(.timeLimit(.minutes(15))) func handsInstallationFilesWithoutAPrivacyRequest() async throws {
            let environment = try #require(environment)
            let serving = PrivacyLog.machinesServingShares(in: try listing(environment))
            try #require(serving.isEmpty, "stop \(serving.joined(separator: ", ")) first: they serve shares")
            // osmatesd is a tool that LaunchServices does not know, and should never hold a decision of its own.
            for identifier in ["com.osmates.OSMates", "com.osmates.OSMates.Worker"] {
                try environment.run(
                    URL(filePath: "/usr/bin/tccutil"), "reset", "SystemPolicyDownloadsFolder", identifier)
            }
            let started = Date.now

            // An IPSW that is not one: osmatesd copies it, loads the copy, and says what it is.
            let ipsw = Self.downloads.appending(path: "osmates-canary-\(UUID().uuidString.prefix(8)).ipsw")
            try Data(repeating: 0x5A, count: 1 << 20).write(to: ipsw)
            defer { try? FileManager.default.removeItem(at: ipsw) }
            let mac = "it-canary-mac-\(UUID().uuidString.prefix(6).lowercased())"
            defer { environment.remove(mac) }
            #expect(throws: (any Error).self) {
                try environment.run(environment.cli, "vm", "create", mac, "--image", "macos", "--ipsw", ipsw.path)
            }
            guard case .interrupted(.failed(let reason))? = try creation(mac, in: environment)?.state else {
                Issue.record("expected the creation interrupted by the file's check")
                return
            }
            #expect(reason.contains(ipsw.lastPathComponent))
            try environment.run(environment.cli, "vm", "delete", mac)

            // Windows media in Downloads, and on another volume.
            let volume = environment.workDirectory.appending(path: "canary-\(UUID().uuidString.prefix(8))")
            let image = volume.appendingPathExtension("dmg")
            let diskutil = URL(filePath: "/usr/sbin/diskutil")
            try environment.run(
                diskutil, "image", "create", "blank", "--size", "128m", "--fs", "APFS", "--volumeName", "Canary",
                image.path)
            try environment.run(diskutil, "image", "attach", "--nobrowse", "--mountPoint", volume.path, image.path)
            defer {
                _ = try? environment.run(diskutil, "eject", volume.path)
                try? FileManager.default.removeItem(at: image)
            }
            for folder in [Self.downloads, volume] {
                let iso = folder.appending(path: "osmates-canary-\(UUID().uuidString.prefix(8)).iso")
                try Data(repeating: 0x42, count: 64 << 20).write(to: iso)
                defer { try? FileManager.default.removeItem(at: iso) }
                // A Windows machine's name has at most 15 characters.
                let name = "it-canary-\(UUID().uuidString.prefix(5).lowercased())"
                defer { environment.remove(name) }
                let creating = try startCreating(
                    [name, "--image", "windows", "--iso", iso.path, "--user", "osmates", "--password-stdin"],
                    input: "Canary-1\n", in: environment)
                defer { creating.terminate() }
                let copied = try await environment.eventually(timeout: .seconds(30)) {
                    guard let status = try creation(name, in: environment) else { return false }
                    if case .inProgress(.copyingInstallationFile, _) = status.state { return false }
                    if case .inProgress(.preparing, _) = status.state { return false }
                    return status.creation.mediaStaged
                }
                #expect(
                    copied, "the copy of a file in \(folder.path) did not finish in 30 seconds\(refusal(of: creating))")
                try environment.run(environment.cli, "vm", "delete", name)
            }

            #expect(try privacyRequests(since: started, in: environment).isEmpty)
        }

        @Test(.timeLimit(.minutes(30))) func resumesADownloadAfterTheDaemonRestarts() async throws {
            let environment = try #require(environment)
            forget("fedora-44")
            let name = "it-resume-\(UUID().uuidString.prefix(6).lowercased())"
            defer { environment.remove(name) }
            let creating = try startCreating(
                [name, "--image", "fedora-44", "--memory", "2G", "--disk", "8G"], in: environment)
            defer { creating.terminate() }
            var before: UInt64 = 0
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    before = try received(name, in: environment) ?? 0
                    return before > 32 << 20
                })

            try environment.run(
                URL(filePath: "/bin/launchctl"), "kickstart", "-k",
                "gui/\(getuid())/\(IntegrationEnvironment.daemonLabel)")

            var after: UInt64?
            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    after = try received(name, in: environment)
                    return after != nil
                }, "the download did not resume by itself")
            #expect((after ?? 0) >= before, "the resumed download started over")
            #expect(
                try await environment.eventually(timeout: .seconds(1200)) {
                    try listing(environment).machines.contains { $0.status.name == name }
                })
        }

        @Test(.timeLimit(.minutes(15))) func cancellingACreationKeepsTheDownloadedPart() async throws {
            let environment = try #require(environment)
            forget("debian-13")
            let name = "it-cancel-\(UUID().uuidString.prefix(6).lowercased())"
            defer { environment.remove(name) }
            let creating = try startCreating([name, "--memory", "2G", "--disk", "8G"], in: environment)
            defer { creating.terminate() }
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    (try received(name, in: environment) ?? 0) > 8 << 20
                })

            try environment.run(environment.cli, "vm", "delete", name)

            #expect(try creation(name, in: environment) == nil, "the name is free again")
            let partial =
                (try FileManager.default.contentsOfDirectory(
                    at: Self.images, includingPropertiesForKeys: [.fileSizeKey]))
                .filter { $0.pathExtension == "download" }
                .compactMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }
            #expect(partial.contains { $0 > 8 << 20 }, "what was downloaded stays for the next creation")
        }

        @Test(.timeLimit(.minutes(20))) func keepsTheThumbnailOfAStoppedMachine() async throws {
            let environment = try #require(environment)
            let name = "it-thumb-\(UUID().uuidString.prefix(6).lowercased())"
            defer { environment.remove(name) }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let machine = try decoder.decode(
                MachineConfiguration.self,
                from: Data(
                    environment.run(
                        environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--display",
                        "1280x800", "--json", timeout: .seconds(1800)
                    ).utf8))
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")

            try environment.run(environment.cli, "vm", "stop", name)

            let bundle = MachineBundle(library: IntegrationTests.CloudImages.library, id: machine.id)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    FileManager.default.fileExists(atPath: bundle.thumbnail.path)
                })
            let source = try #require(CGImageSourceCreateWithURL(bundle.thumbnail as CFURL, nil))
            let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            let width = try #require(properties[kCGImagePropertyPixelWidth] as? Int)
            let height = try #require(properties[kCGImagePropertyPixelHeight] as? Int)
            #expect(max(width, height) <= MachineThumbnail.maximumPixelSize)
        }

        @Test(.timeLimit(.minutes(20))) func tellsClientsOfCreationsAndMachines() async throws {
            let environment = try #require(environment)
            let name = "it-events-\(UUID().uuidString.prefix(6).lowercased())"
            defer { environment.remove(name) }
            let events = Process()
            events.executableURL = environment.cli
            events.arguments = ["vm", "events", "--follow"]
            let output = Pipe()
            events.standardOutput = output
            try events.run()
            defer { events.terminate() }
            try await Task.sleep(for: .seconds(1))

            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", timeout: .seconds(1800))
            try environment.run(environment.cli, "vm", "delete", name)
            try await Task.sleep(for: .seconds(2))
            events.terminate()
            events.waitUntilExit()

            let lines = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .split(separator: "\n").filter { $0.contains("  \(name)  ") }
            #expect(
                lines.map { $0.split(separator: "  ").last.map(String.init) ?? "" } == [
                    "creating", "created", "deleted",
                ])
        }
    }
}
