import Foundation
import OSMatesDomain
import Testing

// Installs Windows 11 from Microsoft's ISO image, which takes about 20 minutes: set OSMATES_WINDOWS_ISO to run it.
extension IntegrationTests {
    @Suite(
        .enabled(if: ProcessInfo.processInfo.environment["OSMATES_WINDOWS_ISO"] != nil, "Set OSMATES_WINDOWS_ISO."))
    struct Windows {
        let environment = IntegrationEnvironment.current
        static let password = "osmates-integration"

        @Test(.timeLimit(.minutes(90)))
        func installsWindowsAndLogsIn() async throws {
            let environment = try #require(environment)
            let iso = try #require(ProcessInfo.processInfo.environment["OSMATES_WINDOWS_ISO"])
            let name = "it-win-\(UUID().uuidString.prefix(6).lowercased())"
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let machine = try decoder.decode(
                MachineConfiguration.self,
                from: Data(
                    IntegrationEnvironment.run(
                        environment.cli,
                        [
                            "vm", "create", name, "--image", "windows", "--iso", iso, "--user", "osmates",
                            "--password-stdin", "--json",
                        ],
                        input: Self.password + "\n"
                    ).utf8))
            let bundle = MachineBundle(library: IntegrationTests.CloudImages.library, id: machine.id)
            let spec = machine.spec(in: bundle)
            defer {
                environment.stop(spec)
                _ = try? environment.run(environment.cli, "vm", "delete", name)
            }
            #expect(machine.operatingSystem == .windows)
            for file in [bundle.configuration, bundle.rootDisk, bundle.firmwareCode, bundle.variableStore] {
                #expect(FileManager.default.fileExists(atPath: file.path), "missing \(file.lastPathComponent)")
            }
            // Setup's discs, the answer file's password with them, are gone.
            for file in [bundle.installationMedia, bundle.answerFile] {
                #expect(!FileManager.default.fileExists(atPath: file.path), "left \(file.lastPathComponent)")
            }
            // The machine's own platform key, and Microsoft's certificates of 2011 and 2023.
            let variables = try FirmwareVariableStore(image: Data(contentsOf: bundle.variableStore))
            let keys = SecureBoot.certificates(in: variables["PK", SecureBoot.globalVariable]?.data ?? Data())
            #expect(keys.count == 1)
            let database = variables["db", SecureBoot.imageSecurityDatabase]?.data ?? Data()
            #expect(SecureBoot.certificates(in: database).count >= SecureBoot.signatureDatabase.count)

            try environment.run(environment.cli, "vm", "start", name)

            // Setup's one automatic logon was cut short by the shutdown that ended it, so the first start logs in.
            let screenshot = environment.workDirectory.appending(path: "\(name).png")
            defer { try? FileManager.default.removeItem(at: screenshot) }
            func screen() throws -> String {
                try environment.run(environment.cli, "vm", "screenshot", name, "--output", screenshot.path)
                return try ScreenText.recognize(in: screenshot)
            }
            // The desktop, with the Microsoft Edge icon, is on the virtio GPU's display alone, at the size of the
            // machine's display: the answer file installed the GPU's driver and chose its display.
            #expect(
                try await environment.eventually(timeout: .seconds(600)) { try screen().contains("Edge") },
                "the desktop did not appear")

            let header = try Data(contentsOf: screenshot).prefix(24)
            #expect(Array(header[16..<24]) == [0, 0, 0x07, 0x80, 0, 0, 0x04, 0xB0], "1920 x 1200")

            // The agent that the answer file installed runs commands, tells the guest's address, and moves files.
            let version = try environment.run(environment.cli, "vm", "exec", name, "--", "cmd.exe", "/c", "ver")
            #expect(version.contains("Microsoft Windows"), "\(version)")
            let info = try environment.run(environment.cli, "vm", "info", name)
            #expect(info.contains(/Windows 11 Pro/) && info.contains(/192\.168\.\d+\.\d+/), "\(info)")
            let file = environment.workDirectory.appending(path: "\(name).bin")
            let returned = environment.workDirectory.appending(path: "\(name)-returned.bin")
            defer {
                try? FileManager.default.removeItem(at: file)
                try? FileManager.default.removeItem(at: returned)
            }
            let contents = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
            try contents.write(to: file)
            try environment.run(environment.cli, "vm", "copy", file.path, "\(name):C:\\Users\\Public\\")
            try environment.run(
                environment.cli, "vm", "copy", "\(name):C:\\Users\\Public\\\(name).bin", returned.path)
            #expect(try Data(contentsOf: returned) == contents)

            // Windows shuts down when its power button is pressed, before the worker would stop the machine. From
            // the second start on, it asks for the password.
            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually(timeout: .seconds(28)) {
                    try environment.status(of: spec)?.state == .stopped
                })
            try environment.run(environment.cli, "vm", "start", name)
            let asksForPassword = try await environment.eventually(timeout: .seconds(300)) {
                if try screen().contains("Password") { return true }
                // A click lifts the lock screen.
                _ = try? environment.run(environment.cli, "vm", "click", name, "400", "300")
                return false
            }
            #expect(asksForPassword, "the sign-in screen did not appear")
            try environment.run(environment.cli, "vm", "type", name, Self.password + "\n")
            #expect(
                try await environment.eventually(timeout: .seconds(300)) { try screen().contains("Edge") },
                "the password did not log in")

            // A snapshot of the running machine's disk, once Windows has written its cache; returning to it boots the
            // disk as it was, without the file written after it.
            try environment.run(
                environment.cli, "vm", "exec", name, "--", "powershell.exe", "-NoProfile", "-Command",
                "Write-VolumeCache -DriveLetter C")
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "copied")
            let marker = "C:\\Users\\Public\\after-snapshot.txt"
            try environment.run(environment.cli, "vm", "exec", name, "--", "cmd.exe", "/c", "echo after>\(marker)")
            try environment.run(environment.cli, "snapshot", "revert", name, "copied")
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    let listing = try environment.run(
                        environment.cli, "vm", "exec", name, "--", "cmd.exe", "/c", "dir /b C:\\Users\\Public")
                    return listing.contains("\(name).bin") && !listing.contains("after-snapshot.txt")
                }, "the reverted disk")
        }
    }
}
