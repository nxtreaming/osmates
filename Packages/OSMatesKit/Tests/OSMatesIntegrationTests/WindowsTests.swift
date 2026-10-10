import Foundation
import OSMatesDomain
import OSMatesImages
import Testing

// Installs Windows 11 from Microsoft's ISO image, which takes about 20 minutes: set OSMATES_WINDOWS_ISO to run it.
extension IntegrationTests {
    @Suite(
        .enabled(if: ProcessInfo.processInfo.environment["OSMATES_WINDOWS_ISO"] != nil, "Set OSMATES_WINDOWS_ISO."))
    struct Windows {
        let environment = IntegrationEnvironment.current
        static let password = "osmates-integration"

        // What WMI reads from the machine's SMBIOS tables (ADR-0039).
        struct Hardware: Decodable, Equatable {
            var uuid: String
            var identifyingNumber: String
            var biosSerialNumber: String
            var boardSerialNumber: String
            var chassisTypes: [Int]
            var biosVersion: String
            var smbiosVersion: String
            var manufacturer: String
            var model: String
            var family: String
            var processor: String
            var enabledCores: Int
            var memory: UInt64
        }

        func hardware(of machine: String, in environment: IntegrationEnvironment) throws -> Hardware {
            let script = """
                $p=Get-CimInstance Win32_ComputerSystemProduct;$b=Get-CimInstance Win32_BIOS;\
                $s=Get-CimInstance Win32_ComputerSystem;$c=@(Get-CimInstance Win32_Processor)[0];\
                [pscustomobject]@{uuid=$p.UUID;identifyingNumber=$p.IdentifyingNumber;\
                biosSerialNumber=$b.SerialNumber;boardSerialNumber=(Get-CimInstance Win32_BaseBoard).SerialNumber;\
                chassisTypes=@((Get-CimInstance Win32_SystemEnclosure).ChassisTypes);biosVersion=$b.SMBIOSBIOSVersion;\
                smbiosVersion=[string]$b.SMBIOSMajorVersion+'.'+$b.SMBIOSMinorVersion;\
                manufacturer=$s.Manufacturer;model=$s.Model;family=$s.SystemFamily;\
                processor=$c.Name;enabledCores=$c.NumberOfEnabledCore;\
                memory=[uint64](Get-CimInstance Win32_PhysicalMemory|Measure-Object Capacity -Sum).Sum}|\
                ConvertTo-Json -Compress
                """
            let output = try environment.guestOutput(machine, "powershell.exe", "-NoProfile", "-Command", script)
            return try JSONDecoder().decode(Hardware.self, from: Data(output.utf8))
        }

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
            defer { environment.remove(name) }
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
            func screen() throws -> String {
                try environment.screenText(of: name)
            }
            // The desktop, with the Recycle Bin, is on the virtio GPU's display alone, at the size of the machine's
            // display: the answer file installed the GPU's driver and chose its display.
            #expect(
                try await environment.eventually(timeout: .seconds(600)) { try screen().contains("Recycle Bin") },
                "the desktop did not appear")

            let screenshot = environment.workDirectory.appending(path: "\(name).png")
            defer { try? FileManager.default.removeItem(at: screenshot) }
            try environment.run(environment.cli, "vm", "screenshot", name, "--output", screenshot.path)
            let header = try Data(contentsOf: screenshot).prefix(24)
            #expect(Array(header[16..<24]) == [0, 0, 0x07, 0x80, 0, 0, 0x04, 0xB0], "1920 x 1200")

            // The agent that the answer file installed runs commands, tells the guest's address, and moves files.
            let version = try environment.run(environment.cli, "vm", "exec", name, "--", "cmd.exe", "/c", "ver")
            #expect(version.contains("Microsoft Windows"), "\(version)")
            let info = try environment.run(environment.cli, "vm", "info", name)
            #expect(info.contains(/Windows 11 Pro/) && info.contains(/192\.168\.\d+\.\d+/), "\(info)")

            // WE-01: Windows sees the machine's identifier as its UUID, and the serial number made from it.
            let installed = try hardware(of: name, in: environment)
            #expect(installed.uuid == machine.id.description, "\(installed)")
            #expect(installed.biosSerialNumber == machine.id.smbiosSerialNumber, "\(installed)")
            #expect(installed.chassisTypes == [1] && installed.smbiosVersion == "3.1")
            #expect(installed.biosVersion == (try await ImageCache().firmware(.edk2SecureBoot).version))
            #expect(
                [installed.manufacturer, installed.model, installed.family]
                    == ["OSMates", "Virtual Machine Arm64", "Virtual Machine"])
            #expect(installed.processor == "OSMates Virtual CPU" && installed.enabledCores == machine.cpuCount)
            #expect(installed.memory == machine.memorySize, "\(installed)")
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

            // ADR-0040: an agent of another protocol, installed as Setup installs one, is replaced with the app's. Its
            // `install` keeps it once it has answered the host's hello, which it refuses for the host's protocol.
            if let variants = IntegrationEnvironment.agentVariants {
                let variant = variants.appending(path: "osmates-agent-windows-arm64.exe")
                let old = try environment.variant(variant, for: .windows)
                let new = try environment.appAgent(for: .windows)
                try environment.run(
                    environment.cli, "vm", "copy", variant.path, "\(name):C:\\Users\\Public\\agent-variant.exe")
                let install = """
                    (Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments \
                    @{CommandLine='C:\\Users\\Public\\agent-variant.exe install'}).ReturnValue
                    """
                _ = try? environment.exec(name, ["powershell.exe", "-NoProfile", "-Command", install])
                let installed = ContinuousClock.now
                #expect(
                    try await environment.eventually(timeout: .seconds(600)) {
                        try environment.showsUpdate(of: name, from: old, to: new)
                    }, "\((try? environment.events(of: name)) ?? [])")
                print("A Windows agent was replaced and updated in \(ContinuousClock.now - installed).")
                let folder = "C:\\Program Files\\OSMates"
                let state = try environment.guestOutput(
                    name, "powershell.exe", "-NoProfile", "-Command",
                    "(Get-FileHash '\(folder)\\osmates-agent.exe').Hash.ToLower();"
                        + "Test-Path '\(folder)\\osmates-agent-previous.exe','\(folder)\\osmates-agent-next.exe';"
                        + "@(Get-MpThreatDetection).Count")
                #expect(
                    state.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                        == [try environment.guestAgent(for: .windows).agentSHA256.hex, "False", "False", "0"],
                    "\(state)")
                try environment.run(environment.cli, "vm", "copy", file.path, "\(name):C:\\Users\\Public\\after.bin")
                #expect(try environment.guestOutput(name, "cmd.exe", "/c", "ver").contains("Microsoft Windows"))
            }

            // Windows shuts down when its power button is pressed, before the worker would stop the machine. From
            // the second start on, it asks for the password.
            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually(timeout: .seconds(28)) {
                    try environment.status(of: spec)?.state == .stopped
                })
            try environment.run(environment.cli, "vm", "start", name)
            // AG-15, AG-17: the agent sees the login screen, and signing in types the password from the Keychain.
            // The first boot's events have shown it already, so it is the screen now that tells.
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    try environment.run(environment.cli, "vm", "info", name).contains("Screen: the login screen shows")
                }, "the login screen")
            let signedIn = try environment.run(environment.cli, "vm", "sign-in", name)
            #expect(signedIn.hasPrefix("Verified"), "\(signedIn)")
            #expect(
                try await environment.eventually(timeout: .seconds(300)) { try screen().contains("Recycle Bin") },
                "the password did not log in")
            #expect(try environment.run(environment.cli, "vm", "events", name).contains("is signed in"))
            #expect(try hardware(of: name, in: environment) == installed, "after a restart")

            // AG-06: text in any layout arrives through the signed-in user's clipboard.
            try environment.run(environment.cli, "vm", "key", name, "cmd")
            try await Task.sleep(for: .seconds(2))
            try environment.run(environment.cli, "vm", "type", name, "notepad\n")
            try await Task.sleep(for: .seconds(5))
            try environment.run(environment.cli, "vm", "type", name, "--method", "paste", "Xin chào Việt Nam")
            #expect(
                try await environment.eventually(timeout: .seconds(30)) { try screen().contains("Xin chào") },
                "the pasted text")

            // AG-07: a click shows in a new frame within 200 ms.
            let session = try MCPSession(cli: environment.cli)
            defer { session.close() }
            _ = try session.call("screen_wait", ["vm": name, "until": "stable", "screenshot": false])
            let clicked = ContinuousClock.now
            let click = try session.call(
                "input_actions", ["vm": name, "actions": [["action": "left_click", "coordinate": [960, 600]]]])
            let latency = ContinuousClock.now - clicked
            let report = ((click["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined()
            #expect(report.contains("Verified"), "\(report)")
            #expect(latency < .milliseconds(200), "a new frame after \(latency)")

            // AG-03, AG-13: a program streams 1 GiB both ways, and files go in at 40 MB/s or more.
            let gibibyte = try environment.makeGibibyte(named: "\(name).gib")
            defer { try? FileManager.default.removeItem(at: gibibyte.url) }
            let copy = "$i=[Console]::OpenStandardInput();$o=[Console]::OpenStandardOutput();$i.CopyTo($o,1048576)"
            let echoed = try environment.sha256(
                of: gibibyte.url, echoedBy: ["powershell.exe", "-NoProfile", "-Command", copy], in: name)
            #expect(echoed == gibibyte.sha256)
            // A just-installed Windows is busy for a while, so the fastest of three copies tells what the channel
            // carries.
            let limit = Duration.milliseconds(1024 * 1000 / 40)
            var fastest = Duration.seconds(3600)
            for _ in 1...3 where fastest >= limit {
                let started = ContinuousClock.now
                try environment.run(
                    environment.cli, "vm", "copy", gibibyte.url.path, "\(name):C:\\Users\\Public\\big.bin")
                fastest = min(fastest, ContinuousClock.now - started)
            }
            #expect(fastest < limit, "1 GiB in \(fastest)")

            // A snapshot of the running machine's disk, which the agent flushes Windows' cache for first; returning
            // to it boots the disk as it was, without the file written after it.
            let snapshot = try environment.run(environment.cli, "snapshot", "create", name, "--name", "copied")
            #expect(!snapshot.contains("power cut"), "\(snapshot)")
            let marker = "C:\\Users\\Public\\after-snapshot.txt"
            try environment.run(environment.cli, "vm", "exec", name, "--", "cmd.exe", "/c", "echo after>\(marker)")
            try environment.run(environment.cli, "snapshot", "revert", name, "copied")
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    let listing = try environment.run(
                        environment.cli, "vm", "exec", name, "--", "cmd.exe", "/c", "dir /b C:\\Users\\Public")
                    return listing.contains("\(name).bin") && !listing.contains("after-snapshot.txt")
                }, "the reverted disk")
            #expect(try hardware(of: name, in: environment) == installed, "after a revert")

            // A clone is another machine to Windows.
            let clone = try decoder.decode(
                MachineConfiguration.self,
                from: Data(try environment.run(environment.cli, "vm", "clone", name, "\(name)-clone", "--json").utf8))
            defer { environment.remove(clone.name) }
            try environment.run(environment.cli, "vm", "start", clone.name, "--wait", "agent")
            // Windows may restart the agent while it takes in the clone's new devices.
            var cloned: Hardware?
            _ = try await environment.eventually(timeout: .seconds(120)) {
                cloned = try? hardware(of: clone.name, in: environment)
                return cloned != nil
            }
            #expect(cloned?.uuid == clone.id.description && cloned?.biosSerialNumber == clone.id.smbiosSerialNumber)
            #expect(cloned?.uuid != installed.uuid && cloned?.biosSerialNumber != installed.biosSerialNumber)
        }
    }
}
