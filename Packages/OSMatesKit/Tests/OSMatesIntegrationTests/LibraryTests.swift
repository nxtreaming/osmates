import Foundation
import ImageIO
import OSMatesDomain
import OSMatesStorage
import OSMatesTesting
import Testing

// Creations, handed files and thumbnails against the signed build (ADR-0047).
extension IntegrationTests {
    @Suite struct Library {
        let environment = IntegrationEnvironment.current
        static let images = URL.cachesDirectory.appending(path: "OSMates/Images", directoryHint: .isDirectory)
        static let downloads = URL.downloadsDirectory

        func listing(_ environment: IntegrationEnvironment) throws -> LibraryListing {
            let decoder = PublishedJSON.decoder()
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

        func privacyRequests(since start: Date) throws -> [String] {
            let log = try IntegrationEnvironment.run(
                URL(filePath: "/usr/bin/log"), PrivacyLog.showArguments(since: start))
            return PrivacyLog.requests(in: log)
        }

        // An ISO of a folder with these files as `hdiutil makehybrid` writes it: UDF by default.
        static func windowsImage(
            _ files: [String: Data], at output: URL, format: [String] = ["-udf", "-udf-version", "1.50"],
            in environment: IntegrationEnvironment
        ) throws {
            let folder = environment.workDirectory.appending(path: "iso-\(UUID().uuidString.prefix(8))")
            defer { try? FileManager.default.removeItem(at: folder) }
            for (path, data) in files {
                let file = folder.appending(path: path)
                try FileManager.default.createDirectory(
                    at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file)
            }
            _ = try IntegrationEnvironment.run(
                URL(filePath: "/usr/bin/hdiutil"), ["makehybrid", "-quiet", "-o", output.path] + format + [folder.path])
        }

        // `vm import` takes one identity and a path, and --preparation-disc has osmatesd write the OSMATES disc
        // into the file the command line opened (ADR-0117).
        @Test(.timeLimit(.minutes(5))) func importTakesOneIdentityAndSavesThePreparationDisc() throws {
            let environment = try #require(environment)
            let both = try IntegrationEnvironment.finished(
                environment.cli,
                ["vm", "import", environment.workDirectory.path, "--new-identity", "--system-uuid", UUID().uuidString])
            #expect(both.status == 64 && both.errors.contains("not both"), "\(both.errors)")
            let none = try IntegrationEnvironment.finished(environment.cli, ["vm", "import"])
            #expect(none.status == 64, "\(none.errors)")
            let extra = try IntegrationEnvironment.finished(
                environment.cli, ["vm", "import", "--preparation-disc", "/dev/null", "--check", "/tmp"])
            #expect(extra.status == 64, "\(extra.errors)")
            let json = try IntegrationEnvironment.finished(
                environment.cli, ["vm", "import", "--preparation-disc", "/dev/null", "--json"])
            #expect(json.status == 64, "\(json.errors)")

            let disc = environment.workDirectory.appending(path: "preparation-\(UUID().uuidString.prefix(6)).iso")
            defer { try? FileManager.default.removeItem(at: disc) }
            try environment.run(environment.cli, "vm", "import", "--preparation-disc", disc.path)
            let image = try Data(contentsOf: disc)
            try #require(image.count > 0x8048)
            #expect(String(decoding: image[0x8001..<0x8006], as: UTF8.self) == "CD001")
            let volume = String(decoding: image[0x8028..<0x8048], as: UTF8.self)
            // hdiutil fills the identifier with (00), not ECMA-119's FILLER (20).
            #expect(
                volume.trimmingCharacters(in: .whitespaces.union(["\0"])) == AgentDisc.volumeName, "\(volume)")
        }

        // Media osmatesd cannot install is refused within 5 seconds, with its reason, exit 65, no creation and
        // nothing copied (ADR-0115).
        @Test(.timeLimit(.minutes(5))) func refusesWindowsMediaItCannotInstall() async throws {
            let environment = try #require(environment)
            typealias Listed = WindowsMediaSamples.ListedImage
            let x64 = WindowsMediaSamples.wim(
                list: WindowsMediaSamples.list([
                    Listed(index: 1, editionID: "Professional", architecture: 9, name: "Windows 11 Pro")
                ]))
            let old = WindowsMediaSamples.wim(
                list: WindowsMediaSamples.list([
                    Listed(index: 1, editionID: "Professional", build: 22631, name: "Windows 11 Pro")
                ]))
            let server = WindowsMediaSamples.wim(list: WindowsMediaSamples.list(WindowsMediaSamples.server2025()))
            let cases: [(String, [String: Data], [String], String)] = [
                ("x64", ["sources/install.wim": Data(x64)], ["-udf"], "x64 PCs"),
                ("server", ["sources/install.wim": Data(server)], ["-udf"], "is Windows Server's evaluation"),
                ("22631", ["sources/install.wim": Data(old)], ["-udf"], "build 22631"),
                ("nowim", ["setup.exe": Data("MZ".utf8)], ["-udf"], "install.wim"),
                (
                    "iso9660", ["sources/install.wim": Data(WindowsMediaSamples.wim())], ["-iso", "-joliet"],
                    "no UDF volume"
                ),
            ]
            for (label, files, format, words) in cases {
                let iso = environment.workDirectory.appending(path: "osmates-\(label).iso")
                try Self.windowsImage(files, at: iso, format: format, in: environment)
                defer { try? FileManager.default.removeItem(at: iso) }
                // A Windows machine's name has at most 15 characters.
                let name = "it-iso-\(label)"
                defer { environment.remove(name) }
                let started = ContinuousClock.now
                var failure: CommandFailure?
                do {
                    _ = try IntegrationEnvironment.run(
                        environment.cli,
                        ["vm", "create", name, "--image", "windows", "--iso", iso.path, "--password-stdin"],
                        input: "Canary-1\n", timeout: .seconds(60))
                } catch let refused as CommandFailure {
                    failure = refused
                }
                let took = ContinuousClock.now - started
                print("Installation media refusal \(label): \(took).")
                #expect(took < .seconds(5), "\(label) took \(took)")
                #expect(failure?.status == 65, "\(label): \(String(describing: failure))")
                #expect(failure?.output.contains(words) == true, "\(label): \(String(describing: failure))")
                #expect(try creation(name, in: environment) == nil, "\(label) left a creation")
            }
        }

        // Microsoft's multi-edition ISO for Arm64, cloned into Downloads, read through the descriptor the CLI
        // hands osmatesd, in under 2 seconds and without a privacy request. A choice the ISO lacks is refused with what
        // it holds, before anything is recorded.
        @Test(.timeLimit(.minutes(5)), .enabled(if: ProcessInfo.processInfo.environment["OSMATES_WINDOWS_ISO"] != nil))
        func readsMicrosoftsWindowsISO() async throws {
            let environment = try #require(environment)
            let cached = URL(filePath: try #require(ProcessInfo.processInfo.environment["OSMATES_WINDOWS_ISO"]))
            let clone = Self.downloads.appending(path: "osmates-\(UUID().uuidString.prefix(8)).iso")
            try environment.run(URL(filePath: "/bin/cp"), "-c", cached.path, clone.path)
            defer { try? FileManager.default.removeItem(at: clone) }
            let started = Date.now
            let name = "it-ms-iso"
            defer { environment.remove(name) }
            for (choice, words) in [
                (["--edition", "server"], "Windows 11 Home, Windows 11 Home Single Language"),
                (["--language", "xx-XX"], "en-US"),
            ] {
                let began = ContinuousClock.now
                var failure: CommandFailure?
                do {
                    _ = try IntegrationEnvironment.run(
                        environment.cli,
                        ["vm", "create", name, "--image", "windows", "--iso", clone.path, "--password-stdin"] + choice,
                        input: "Canary-1\n", timeout: .seconds(60))
                } catch let refused as CommandFailure {
                    failure = refused
                }
                let took = ContinuousClock.now - began
                print("Installation media Microsoft's ISO: read and refused \(choice) in \(took).")
                #expect(took < .seconds(2) + .seconds(1), "\(choice): \(took), the CLI's own start included")
                #expect(failure?.output.contains(words) == true, "\(String(describing: failure))")
                #expect(failure?.output.contains("Windows 11 Pro") == true || choice.first == "--language")
                #expect(try creation(name, in: environment) == nil)
            }
            #expect(try privacyRequests(since: started).isEmpty)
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
            #expect(reason.description.contains(ipsw.lastPathComponent))
            try environment.run(environment.cli, "vm", "delete", mac)

            // Windows media in Downloads, and on another volume.
            let image = environment.workDirectory.appending(path: "canary-\(UUID().uuidString.prefix(8)).dmg")
            let diskutil = URL(filePath: "/usr/sbin/diskutil")
            try environment.run(
                diskutil, "image", "create", "blank", "--size", "128m", "--fs", "APFS", "--volumeName", "Canary",
                image.path)
            let mountPoint = try PrivateMountPoint(in: environment.workDirectory)
            let volume = mountPoint.url
            try environment.run(diskutil, "image", "attach", "--nobrowse", "--mountPoint", volume.path, image.path)
            defer {
                _ = try? environment.run(diskutil, "eject", volume.path)
                try? mountPoint.remove()
                try? FileManager.default.removeItem(at: image)
            }
            for folder in [Self.downloads, volume] {
                // A UDF image with an Arm64 image list, which osmatesd reads before the copy and then copies; 64 MiB
                // of anything else would be refused before (ADR-0115).
                let iso = folder.appending(path: "osmates-canary-\(UUID().uuidString.prefix(8)).iso")
                try Self.windowsImage(
                    [
                        "sources/install.wim": Data(WindowsMediaSamples.wim()),
                        "padding": Data(repeating: 0x42, count: 64 << 20),
                    ],
                    at: iso, in: environment)
                defer { try? FileManager.default.removeItem(at: iso) }
                // A Windows machine's name has at most 15 characters.
                let name = "it-canary-\(UUID().uuidString.prefix(5).lowercased())"
                defer { environment.remove(name) }
                let creating = try environment.startCreating(
                    [name, "--image", "windows", "--iso", iso.path, "--user", "osmates", "--password-stdin"],
                    input: "Canary-1\n")
                defer { creating.terminate() }
                let copied = try await environment.eventually(timeout: .seconds(30)) {
                    guard let status = try creation(name, in: environment) else { return false }
                    if case .inProgress(.copyingInstallationFile, _) = status.state { return false }
                    if case .inProgress(.preparing, _) = status.state { return false }
                    // A file that is no Windows media is refused once copied, and its copy goes (ADR-0104).
                    return status.creation.mediaStaged || status.creation.failure?.code == "installationMediaRefused"
                }
                #expect(
                    copied, "the copy of a file in \(folder.path) did not finish in 30 seconds\(refusal(of: creating))")
                try environment.run(environment.cli, "vm", "delete", name)
            }

            #expect(try privacyRequests(since: started).isEmpty)
        }

        @Test(.timeLimit(.minutes(30))) func resumesADownloadAfterTheDaemonRestarts() async throws {
            let environment = try #require(environment)
            forget("fedora-44")
            let name = "it-resume-\(UUID().uuidString.prefix(6).lowercased())"
            defer { environment.remove(name) }
            let creating = try environment.startCreating(
                [name, "--image", "fedora-44", "--memory", "2G", "--disk", "8G"])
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
            let creating = try environment.startCreating([name, "--memory", "2G", "--disk", "8G"])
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
            let decoder = PublishedJSON.decoder()
            let machine = try decoder.decode(
                MachineDetails.self,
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
