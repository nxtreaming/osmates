import CryptoKit
import Foundation
import OSMatesDomain
import OSMatesImages
import OSMatesPlatform
import Synchronization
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

        // WG-03: a program the agent names fails before anyone is signed in at the screen.
        func expectsNotSignedIn(_ name: String, in environment: IntegrationEnvironment) {
            let failure = environment.failure(["vm", "exec", name, "--desktop", "--", "whoami.exe"])
            #expect(failure?.contains("Nobody is signed in") == true, "\(failure ?? "it ran")")
            #expect(failure?.contains("vm sign-in") == true, "\(failure ?? "it ran")")
        }

        func detach(_ name: String, _ options: [String], _ argv: [String], in environment: IntegrationEnvironment)
            throws -> String
        {
            let started = try IntegrationEnvironment.run(
                environment.cli, ["vm", "exec", "--detach", name] + options + ["--"] + argv)
            return try #require(started.firstMatch(of: /job-[0-9a-f]+/).map { String($0.output) }, "\(started)")
        }

        // FX-18: a program with unsaved work, whose window cancels its own closing.
        static let refusesToClose = """
            Add-Type -AssemblyName System.Windows.Forms; $f = New-Object System.Windows.Forms.Form; \
            $f.Text = 'FX-18'; $f.Add_FormClosing({ $_.Cancel = $true }); [System.Windows.Forms.Application]::Run($f)
            """

        // FX-18: what Windows logs about its power.
        enum PowerLog {
            // Kernel-Power 41: a start after a stop that was not a shutdown.
            static let crashes = """
                @(Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-Kernel-Power';\
                Id=41} -ErrorAction SilentlyContinue).Count
                """
            // The newest Kernel-Power 566 since the boot reads "1 12" once the power plan has turned the display off
            // for idleness: NextSessionType 1, as measured, and MonitorReason 12, IdleTimeout in the SDK.
            static let displayOff = """
                $b = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime; \
                $e = Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-Kernel-Power';\
                Id=566;StartTime=$b} -MaxEvents 1 -ErrorAction SilentlyContinue; \
                if ($e) { $d = ([xml]$e.ToXml()).Event.EventData.Data; \
                ($d | ? Name -eq 'NextSessionType').'#text' + ' ' + ($d | ? Name -eq 'MonitorReason').'#text' }
                """

            // User32 1074 names the program that shut Windows down; the newest `count`, newest first.
            static func shutdowns(_ count: Int) -> String {
                "(Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='User32';Id=1074} -MaxEvents \(count))"
                    + ".ForEach({ $_.Properties[0].Value })"
            }
        }

        func powerLog(_ script: String, of name: String, in environment: IntegrationEnvironment) throws -> String {
            try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", script)
        }

        // FX-18: once the power plan has turned the display off, a minute after the last input, `vm stop` has the
        // agent shut Windows down, without a press of the power button, which would only turn the display on.
        func stopsWithTheDisplayOff(
            _ name: String, _ spec: VirtualMachineSpec, in environment: IntegrationEnvironment
        ) async throws {
            try environment.run(
                environment.cli, "vm", "exec", name, "--", "powercfg.exe", "/change", "monitor-timeout-ac", "1")
            #expect(
                try await environment.eventually(timeout: .seconds(150)) {
                    try powerLog(PowerLog.displayOff, of: name, in: environment) == "1 12"
                }, "the display did not turn off")
            let mark = try environment.lastEvent(of: name)
            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually(timeout: .seconds(28)) {
                    try environment.status(of: spec)?.state == .stopped
                })
            #expect(
                try environment.event("stopping: Asking the guest agent to shut the guest down.", of: name, after: mark)
                    != nil)
            #expect(try environment.event("Pressing the power button", of: name, after: mark) == nil)
        }

        // Windows raises consent prompts of its own, as at the first sign-in, so a step answers only one that shows
        // after event `start`. Returns that prompt's event, nil when none showed.
        func answerConsent(
            shownAfter start: UInt64, with key: String, in name: String, _ environment: IntegrationEnvironment
        ) async throws -> UInt64? {
            var shown: UInt64?
            _ = try await environment.eventually(timeout: .seconds(30)) {
                shown = try environment.event("a system prompt shows: elevation", of: name, after: start)
                return shown != nil
            }
            guard shown != nil else { return nil }
            // The event comes once consent.exe runs, which draws the prompt after that.
            _ = try? environment.run(environment.cli, "vm", "wait", name, "--until", "stable", "--timeout", "10")
            try environment.run(environment.cli, "vm", "key", name, key)
            return shown
        }

        // The user's desktop is on the screen. Vision reads the taskbar's search box at every size and scale; at 200% it
        // reads the white labels of the desktop's icons on the wallpaper as "Recydle Bin", "Microsett", or not at all.
        func showsTheDesktop(_ name: String, in environment: IntegrationEnvironment) throws -> Bool {
            try environment.screenText(of: name).contains("Search")
        }

        func isRunning(_ image: String, in name: String, _ environment: IntegrationEnvironment) throws -> Bool {
            try environment.guestOutput(name, "tasklist.exe", "/fi", "imagename eq \(image)").lowercased()
                .contains(image.lowercased())
        }

        // WG-03: a desktop program runs as the user at the screen, with their profile, groups, folder and PATH; the
        // same program without desktop runs as LocalSystem. `user` names who is expected, and needs desktop.
        func checksTheDesktop(_ name: String, in environment: IntegrationEnvironment) throws {
            let desktopUser = try environment.guestOutput(name, options: ["--desktop"], "whoami.exe")
            #expect(desktopUser.lowercased().hasSuffix("\\osmates"), "\(desktopUser)")
            #expect(try environment.guestOutput(name, "whoami.exe").lowercased() == "nt authority\\system")

            let groups = try environment.guestOutput(name, options: ["--desktop"], "whoami.exe", "/groups")
            #expect(groups.contains("Medium Mandatory Level"), "\(groups)")
            let folder = try environment.guestOutput(name, options: ["--desktop"], "cmd.exe", "/c", "cd")
            #expect(folder == "C:\\Users\\osmates", "\(folder)")
            // LocalSystem's PATH has its own profile's WindowsApps, not the user's.
            let userApps = "C:\\Users\\osmates\\AppData\\Local\\Microsoft\\WindowsApps"
            let path = try environment.guestOutput(name, options: ["--desktop"], "cmd.exe", "/c", "echo %PATH%")
            #expect(path.contains(userApps), "\(path)")
            let systemPath = try environment.guestOutput(name, "cmd.exe", "/c", "echo %PATH%")
            #expect(!systemPath.contains("\\Users\\osmates"), "\(systemPath)")

            let other = environment.failure([
                "vm", "exec", name, "--desktop", "--user", "Administrator", "--", "whoami.exe",
            ])
            #expect(other?.lowercased().contains("osmates is signed in") == true, "\(other ?? "it ran")")
            let unknown = environment.failure([
                "vm", "exec", name, "--desktop", "--user", "nosuchuser", "--", "whoami.exe",
            ])
            #expect(unknown?.contains("Windows has no account \"nosuchuser\"") == true, "\(unknown ?? "it ran")")
            let needsDesktop = environment.failure(["vm", "exec", name, "--user", "osmates", "--", "whoami.exe"])
            #expect(needsDesktop?.contains("desktop") == true, "\(needsDesktop ?? "it ran")")
        }

        // WG-03: the machine type picks which code of a multi-architecture program runs. An Arm64X image is Arm64 by
        // default and Arm64EC under x64; an x64 image is x64; an image without the asked code fails with 216,
        // ERROR_EXE_MACHINE_TYPE_MISMATCH.
        func checksTheArchitecture(_ name: String, in environment: IntegrationEnvironment) throws {
            guard let probes = IntegrationEnvironment.archProbes else { return }
            let publicDir = "C:\\Users\\Public"
            for probe in ["arch-probe-arm64x.exe", "arch-probe-x64.exe", "arch-probe-admin.exe"] {
                try environment.run(
                    environment.cli, "vm", "copy", probes.appending(path: probe).path, "\(name):\(publicDir)\\")
            }
            let arm64x = "\(publicDir)\\arch-probe-arm64x.exe"
            let x64 = "\(publicDir)\\arch-probe-x64.exe"
            for options in [[], ["--arch", "arm64"], ["--desktop"], ["--desktop", "--arch", "arm64"]] {
                let output = try environment.guestOutput(name, options: options, arm64x)
                #expect(output.hasPrefix("arm64 in-job=1"), "\(options): \(output)")
            }
            for options in [["--arch", "x64"], ["--desktop", "--arch", "x64"]] {
                let output = try environment.guestOutput(name, options: options, arm64x)
                #expect(output.hasPrefix("arm64ec in-job=1"), "\(options): \(output)")
            }
            #expect(try environment.guestOutput(name, x64).hasPrefix("x64 in-job=1"))
            for (architecture, program) in [("arm64", x64), ("x64", "whoami.exe")] {
                let failure = environment.failure(["vm", "exec", name, "--arch", architecture, "--", program])
                #expect(failure?.contains("os error 216") == true, "\(program): \(failure ?? "it ran")")
            }
        }

        // WG-03: a signal, a timeout and job cancel end the whole job in the user's session from session 0; what a
        // launcher starts goes with it, and a packaged app the system starts for it does not; starts do not inherit
        // each other's pipes; an elevation-manifest program fails with 740 and raises consent through cmd.
        func checksTheLifetime(_ name: String, in environment: IntegrationEnvironment) async throws {
            let winver = try detach(name, ["--desktop"], ["winver.exe"], in: environment)
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try environment.screenText(of: name).contains("About Windows")
                }, "the desktop window did not show")
            try environment.run(environment.cli, "job", "cancel", winver)
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    !(try isRunning("winver.exe", in: name, environment))
                }, "job cancel did not end the session-1 job from session 0")

            // `start` in cmd passes cmd's output on, which would keep the job's output open; Start-Process does not.
            let launched = try environment.guestOutput(
                name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command",
                "Start-Process winver.exe; Start-Sleep 3; (Get-Process winver).Count")
            #expect(launched == "1", "\(launched)")
            #expect(!(try isRunning("winver.exe", in: name, environment)), "a launcher's child outlived its job")
            // A packaged app is started by the system, outside the job.
            try environment.run(
                environment.cli, "vm", "exec", name, "--desktop", "--", "cmd.exe", "/c", "start", "ms-settings:")
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try isRunning("SystemSettings.exe", in: name, environment)
                }, "Settings ended with the job that asked for it")
            _ = try? environment.exec(name, ["taskkill.exe", "/f", "/im", "SystemSettings.exe"])

            let started = ContinuousClock.now
            let timedOut = environment.failure(
                ["vm", "exec", name, "--desktop", "--timeout", "5", "--", "ping.exe", "-n", "60", "127.0.0.1"])
            #expect(timedOut?.contains("killed after 5 seconds") == true, "\(timedOut ?? "it ran")")
            #expect(ContinuousClock.now - started < .seconds(15))
            #expect(!(try isRunning("PING.EXE", in: name, environment)), "the timed-out program was left running")

            // A long-lived program holds only its own pipes, so short ones beside it end at once.
            let pings = [
                try detach(name, ["--desktop"], ["ping.exe", "-n", "120", "127.0.0.1"], in: environment),
                try detach(name, [], ["ping.exe", "-n", "120", "127.0.0.1"], in: environment),
            ]
            let echoes = Mutex([String?](repeating: nil, count: 8))
            let concurrent = ContinuousClock.now
            DispatchQueue.concurrentPerform(iterations: 8) { index in
                let output = try? environment.guestOutput(
                    name, options: index < 4 ? ["--desktop"] : [], "cmd.exe", "/c", "echo \(index)")
                echoes.withLock { $0[index] = output }
            }
            #expect(echoes.withLock { $0 } == (0..<8).map { String($0) })
            #expect(ContinuousClock.now - concurrent < .seconds(10))
            for ping in pings {
                try environment.run(environment.cli, "job", "cancel", ping)
            }

            guard IntegrationEnvironment.archProbes != nil else { return }
            let admin = "C:\\Users\\Public\\arch-probe-admin.exe"
            let elevation = environment.failure(["vm", "exec", name, "--desktop", "--", admin])
            #expect(elevation?.contains("740") == true, "\(elevation ?? "it ran")")
            let declining = try environment.lastEvent(of: name)
            let consent = try detach(name, ["--desktop"], ["cmd.exe", "/c", "start", "", admin], in: environment)
            let declined = try await answerConsent(shownAfter: declining, with: "escape", in: name, environment)
            #expect(declined != nil, "the consent prompt did not raise an elevation event")
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try environment.run(environment.cli, "job", "status", consent).contains("succeeded")
                }, "cmd did not end once consent was declined")
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try environment.event(
                        "the system prompt closed: elevation", of: name, after: declined ?? declining) != nil
                }, "the declined prompt did not close")

            // A program the consent prompt lets run is created by the system, yet in the asking program's job.
            let approving = try environment.lastEvent(of: name)
            let asking = try detach(
                name, ["--desktop"],
                ["powershell.exe", "-NoProfile", "-Command", "Start-Process winver.exe -Verb RunAs; Start-Sleep 120"],
                in: environment)
            #expect(
                try await answerConsent(shownAfter: approving, with: "alt+y", in: name, environment) != nil,
                "RunAs raised no consent prompt")
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try isRunning("winver.exe", in: name, environment)
                }, "the elevated program did not start")
            try environment.run(environment.cli, "job", "cancel", asking)
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    !(try isRunning("winver.exe", in: name, environment))
                }, "the elevated program outlived the job that asked for it")
        }

        // WG-03, ADR-0041: a throwaway clone boots to its login screen and is signed in with the password it kept. The
        // run stops the clone, which is deleted once its worker stops (ADR-0033).
        func checksADesktopRun(_ name: String, in environment: IntegrationEnvironment) async throws {
            let user = try environment.run(environment.cli, "run", name, "--desktop", "--", "whoami.exe")
            #expect(user.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasSuffix("\\osmates"), "\(user)")
            #expect(
                try await environment.eventually(timeout: .seconds(90)) {
                    try environment.virtualMachines().allSatisfy { !$0.name.hasPrefix("\(name)-run-") }
                }, "the throwaway clone was not deleted")
        }

        // FX-19: keeps the disk busy while the host clones or deletes files that share the machine's blocks.
        static let diskLoad = """
            $ErrorActionPreference = 'Stop'
            New-Item -ItemType Directory -Force C:\\osmates-load | Out-Null
            $p = 'C:\\osmates-load\\load.bin'
            $b = New-Object byte[] (1MB)
            (New-Object Random).NextBytes($b)
            while ($true) {
                $f = [IO.FileStream]::new($p, [IO.FileMode]::Create, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None, \
            1MB, [IO.FileOptions]::WriteThrough)
                for ($i = 0; $i -lt 256; $i++) { $f.Write($b, 0, $b.Length) }
                $f.Flush($true)
                $f.Close()
                $f = [IO.FileStream]::new($p, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None, 1MB, \
            [IO.FileOptions]::None)
                while ($f.Read($b, 0, $b.Length) -gt 0) {}
                $f.Close()
                # Lets Get-Content read the file meanwhile, which Add-Content in Windows PowerShell does not.
                $l = [DateTime]::UtcNow.ToString('o') + [Environment]::NewLine
                [IO.File]::AppendAllText('C:\\osmates-load\\loops.txt', $l)
            }
            """

        // Through Win32_Process so that it outlives the agent's request.
        func startsADiskLoad(in name: String, _ environment: IntegrationEnvironment) async throws -> String {
            let encoded = Data(Self.diskLoad.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }).base64EncodedString()
            // A reverted disk may hold the folder of a load that ran when its snapshot was taken.
            let started = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "Remove-Item -Recurse -Force C:\\osmates-load -ErrorAction SilentlyContinue; "
                    + "$r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments "
                    + "@{CommandLine='powershell.exe -NoProfile -EncodedCommand \(encoded)'}; "
                    + "\"$($r.ReturnValue) $($r.ProcessId)\"")
            let process = try #require(started.wholeMatch(of: /0 (\d+)/).map { String($0.output.1) }, "\(started)")
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.guestOutput(
                        name, "powershell.exe", "-NoProfile", "-Command", "Test-Path C:\\osmates-load\\loops.txt")
                        == "True"
                }, "the load made no pass")
            return process
        }

        func stopsTheDiskLoad(_ process: String, in name: String, _ environment: IntegrationEnvironment) throws {
            try environment.run(
                environment.cli, "vm", "exec", name, "--", "powershell.exe", "-NoProfile", "-Command",
                "Stop-Process -Id \(process) -Force -ErrorAction SilentlyContinue; Start-Sleep 1; "
                    + "Remove-Item -Recurse -Force C:\\osmates-load")
        }

        // FX-19: the guest's clock before a trigger, or its boot when the trigger is one, and how many times Windows
        // has started. A boot that is the trigger follows what Windows takes for a power cut, the snapshot of a running
        // machine.
        struct SourceMark {
            var time: String
            var starts: String
            var isBoot = false
        }

        // Kernel-General 12, one for each start: LastBootUpTime moves whenever the clock is set, as after a pause.
        static let starts = """
            @(Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-Kernel-General';Id=12} \
            -ErrorAction SilentlyContinue).Count
            """

        func marksTheSource(
            _ name: String, atItsBoot isBoot: Bool = false, in environment: IntegrationEnvironment
        ) throws -> SourceMark {
            let time =
                isBoot
                ? "(Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().ToString('o')"
                : "[DateTime]::UtcNow.ToString('o')"
            let lines = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command", "\(time); \(Self.starts)"
            ).split(whereSeparator: \.isNewline).map(String.init)
            return SourceMark(time: try #require(lines.first), starts: try #require(lines.last), isBoot: isBoot)
        }

        // FX-19: after a clone, a snapshot or a clone's deletion, which can hold the running machine's disk on the
        // host for tens of seconds, the machine answers within a minute, the load goes on, it started no more, and its
        // logs have no storage or NTFS event but the resets', no service that ended and no failed page-in (ADR-0052).
        // Other warnings and errors pass: Windows on the engine logs TPM 15, TPM-WMI and DCOM 10016 ones anyway.
        func checksTheSource(
            _ name: String, since mark: SourceMark, loaded: Bool, after trigger: String,
            in environment: IntegrationEnvironment
        ) async throws {
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.guestOutput(name, "cmd.exe", "/c", "ver").contains("Microsoft Windows")
                }, "the source after \(trigger)")
            let now = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command", "[DateTime]::UtcNow.ToString('o')")
            if loaded {
                let passed = """
                    [DateTime]::Parse((Get-Content C:\\osmates-load\\loops.txt -Tail 1)) -gt [DateTime]::Parse('\(now)')
                    """
                #expect(
                    try await environment.eventually(timeout: .seconds(60)) {
                        try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", passed) == "True"
                    }, "the load stopped after \(trigger)")
            }
            #expect(
                try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", Self.starts)
                    == mark.starts, "Windows started again after \(trigger)")
            let script = """
                $s = [DateTime]::Parse('\(mark.time)'); \
                $e = @(@('System', 'Application').ForEach({ Get-WinEvent -FilterHashtable @{LogName=$_; \
                StartTime=$s; Level=1,2,3} -ErrorAction SilentlyContinue })); \
                $e | % { $_.LogName + '|' + $_.ProviderName + '|' + $_.Id + '|' + \
                ((($_.Properties | % { $_.Value }) -join ' ') -replace '\\s+', ' ') }
                """
            let events = try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", script)
                .split(whereSeparator: \.isNewline).map { $0.split(separator: "|", maxSplits: 3).map(String.init) }
                .filter { $0.count >= 3 }
            let storage: Set = ["stornvme", "disk", "volmgr"]
            var allowed: [String: Int] = [:]
            var failures: [String] = []
            for event in events {
                let (log, provider, id) = (event[0], event[1].lowercased(), Int(event[2]) ?? 0)
                let data = event.count > 3 ? event[3].lowercased() : ""
                let line = event.joined(separator: " ")
                switch (log, provider, id) {
                case ("System", "stornvme", 129), ("System", "disk", 153), ("Application", "esent", 508):
                    allowed["\(event[1]) \(id)", default: 0] += 1
                case ("System", "microsoft-windows-kernel-power", 41):
                    if !mark.isBoot { failures.append(line) }
                // Windows reports older dumps again too (spike S10); without a new boot it is not this one.
                case ("System", "microsoft-windows-wer-systemerrorreporting", 1001):
                    if mark.isBoot { failures.append(line) }
                // STATUS_IN_PAGE_ERROR: a process could not page its code in.
                case ("Application", "application error", 1000):
                    if data.contains("c0000006") { failures.append(line) }
                case ("System", "service control manager", 7031), ("System", "service control manager", 7034),
                    ("Application", "esent", 533), ("Application", "application error", 1005):
                    failures.append(line)
                // StorPort and NTFS log as Microsoft-Windows-StorPort and Microsoft-Windows-Ntfs, or Ntfs.
                case ("System", _, _)
                where storage.contains(provider) || provider.contains("storport") || provider.contains("ntfs"):
                    failures.append(line)
                default:
                    break
                }
            }
            #expect(failures.isEmpty, "after \(trigger): \(failures)")
            print("The source after \(trigger): \(allowed.isEmpty ? "no resets" : "\(allowed)").")
        }

        // WG-03: a locked screen does not stop a desktop program, a disconnected session is not signed in, and signing
        // out ends the session's programs. A window opened while the screen is locked is on the user's desktop once it
        // is unlocked, behind the window that was active before the lock (ADR-0041).
        func checksLockAndSignOut(_ name: String, in environment: IntegrationEnvironment) async throws {
            try environment.run(
                environment.cli, "vm", "exec", name, "--desktop", "--", "rundll32.exe", "user32.dll,LockWorkStation")
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try environment.run(environment.cli, "vm", "info", name).contains("screen is locked")
                }, "the screen did not lock")
            #expect(
                environment.failure(["vm", "exec", name, "--desktop", "--", "whoami.exe"]) == nil,
                "a locked screen stopped a desktop program")
            let winver = try detach(name, ["--desktop"], ["winver.exe"], in: environment)
            let unlocked = try environment.run(environment.cli, "vm", "sign-in", name)
            #expect(unlocked.hasPrefix("Verified"), "\(unlocked)")
            // A desktop program sees only its own desktop's windows, and a main window is a visible one.
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try environment.guestOutput(
                        name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command",
                        "(Get-Process winver).MainWindowTitle") == "About Windows"
                }, "the window started while locked is not on the desktop")
            try environment.run(environment.cli, "job", "cancel", winver)

            try environment.run(environment.cli, "vm", "exec", name, "--desktop", "--", "tsdiscon.exe")
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.run(environment.cli, "vm", "info", name).contains("Screen: the login screen shows")
                }, "disconnecting did not reach the login screen")
            expectsNotSignedIn(name, in: environment)
            #expect(try environment.run(environment.cli, "vm", "sign-in", name).hasPrefix("Verified"))
            #expect(environment.failure(["vm", "exec", name, "--desktop", "--", "whoami.exe"]) == nil)

            try environment.run(environment.cli, "vm", "exec", name, "--desktop", "--", "shutdown.exe", "/l")
            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    try environment.run(environment.cli, "vm", "info", name).contains("Screen: the login screen shows")
                }, "sign-out did not reach the login screen")
            expectsNotSignedIn(name, in: environment)
            #expect(try environment.run(environment.cli, "vm", "sign-in", name).hasPrefix("Verified"))
            #expect(
                try await environment.eventually(timeout: .seconds(120)) { try showsTheDesktop(name, in: environment) },
                "the screen did not return after signing in: \((try? environment.screenText(of: name)) ?? "")")
        }

        // WE-05, ADR-0042: NetKVM, which the answer file put in the driver store, is attestation-signed and loads, as
        // viogpudo does; it drives the virtio-net device with the spec's MAC address; and the guest downloads from a
        // server in the test process at 3 Gbit/s or more, in frames that Windows' segment coalescing takes whole.
        // What it downloads and uploads arrives unchanged.
        func checksTheNetwork(_ name: String, macAddress: MACAddress, in environment: IntegrationEnvironment) throws {
            let drivers = try environment.guestOutput(name, "pnputil.exe", "/enum-drivers")
                .replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n")
            for driver in ["netkvm.inf", "viogpudo.inf"] {
                let entry = drivers.first { block in
                    block.split(separator: "\n").contains { $0.hasPrefix("Original Name:") && $0.hasSuffix(driver) }
                }
                #expect(
                    entry?.contains(/Signer Name: +Microsoft Windows Hardware Compatibility Publisher/) == true,
                    "\(driver): \(entry ?? "not in the driver store")")
            }
            // Code Integrity's refusals: unsigned (3033, 3077) and their signature details (3089).
            let refusals = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "@(Get-WinEvent -FilterHashtable @{LogName='Microsoft-Windows-CodeIntegrity/Operational';"
                    + "Id=3033,3077,3089} -ErrorAction SilentlyContinue | "
                    + "Where-Object { $_.Message -match 'netkvm|viogpudo' }).Count")
            #expect(refusals == "0")
            let adapter = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "$a = Get-NetAdapter -InterfaceDescription 'Red Hat VirtIO Ethernet Adapter*'; "
                    + "\"$($a.Status) $($a.MacAddress) $($a.Name)\"")
            let hyphenated = macAddress.description.uppercased().replacingOccurrences(of: ":", with: "-")
            #expect(adapter.hasPrefix("Up \(hyphenated) "), "\(adapter)")
            let adapterName = adapter.split(separator: " ", maxSplits: 2).last.map(String.init) ?? ""

            let server = try ByteServer(size: 4 << 30)
            defer { server.stop() }
            let gateway = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "(Get-NetRoute -DestinationPrefix '0.0.0.0/0' | Select-Object -First 1).NextHop")
            let url = "http://\(gateway):\(server.port)/"
            // A just-installed Windows is busy for a while, so the fastest of three downloads tells what the network
            // carries.
            var fastest = 0
            for _ in 1...3 where fastest < 375_000_000 {
                let result = try environment.guestOutput(
                    name, "curl.exe", "-s", "-o", "NUL", "-w", "%{size_download} %{speed_download}", url)
                let fields = result.split(separator: " ").compactMap { Int($0) }
                #expect(fields.first == server.size, "\(result)")
                fastest = max(fastest, fields.last ?? 0)
            }
            #expect(fastest >= 375_000_000, "3 Gbit/s from the host, got \(fastest * 8 / 1_000_000) Mbit/s")
            print("Windows downloaded at \(fastest * 8 / 1_000_000) Mbit/s.")
            let coalesced = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "(Get-NetAdapterStatistics -Name '\(adapterName)').RscStatistics.CoalescedPackets")
            #expect((Int(coalesced) ?? 0) > 0, "\(coalesced)")

            let count = 256 << 20
            let download = "C:\\Users\\Public\\download.bin"
            _ = try environment.guestOutput(name, "curl.exe", "-s", "-o", download, "\(url)\(count)")
            #expect(try sha256(of: download, in: name, environment) == ByteServer.sha256(ofFirst: count))

            let upload = "C:\\Users\\Public\\upload.bin"
            let random = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "$b = [byte[]]::new(\(count)); [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b); "
                    + "[IO.File]::WriteAllBytes('\(upload)', $b)")
            #expect(random.isEmpty, "\(random)")
            let sent = try environment.guestOutput(name, "curl.exe", "-s", "-T", upload, "-w", "%{speed_upload}", url)
            let uploaded = ByteServer.Upload(length: count, sha256: try sha256(of: upload, in: name, environment))
            #expect(server.uploads.withLock { $0 } == [uploaded])
            print("Windows uploaded at \((Int(sent) ?? 0) * 8 / 1_000_000) Mbit/s.")
        }

        // A just-installed Windows is busy for a while, so the best of three fio runs counts (WE-04, ADR-0046).
        func measuresTheDisk(_ name: String, in environment: IntegrationEnvironment) throws {
            let installer = try #require(IntegrationEnvironment.fioInstaller, "make integration sets OSMATES_FIO_MSI")
            try environment.run(environment.cli, "vm", "copy", installer.path, "\(name):C:\\Users\\Public\\")
            try environment.run(
                environment.cli, "vm", "exec", name, "--", "msiexec.exe", "/i",
                "C:\\Users\\Public\\\(installer.lastPathComponent)", "/qn")
            // By its path: the agent's PATH predates the one the installer changed.
            let fio = "C:\\Program Files\\fio\\fio.exe"
            let file = [
                "--filename=C\\:\\osmates-fio.dat", "--size=4g", "--direct=1", "--ioengine=windowsaio", "--thread",
                "--output-format=json",
            ]
            let common = file + ["--time_based", "--runtime=10", "--ramp_time=3"]
            // The disk image goes through the host's page cache, whose state would decide a cold run: fio lays the
            // file out and reads it once first. What stays cached still depends on the host's memory pressure.
            let warmUp = try environment.exec(
                name, [fio] + file + ["--name=warm-up", "--rw=read", "--bs=1m", "--iodepth=8", "--numjobs=1"],
                options: ["--timeout", "300"])
            #expect(warmUp.exitCode == 0, "\(String(decoding: warmUp.standardError, as: UTF8.self))")
            func runs(_ job: [String], _ value: (FioReport.Direction) -> Double) throws -> [Double] {
                try (1...3).map { _ in
                    let result = try environment.exec(name, [fio] + common + job)
                    let report = try JSONDecoder().decode(FioReport.self, from: result.standardOutput)
                    return value(
                        try #require(report.jobs.first, "\(String(decoding: result.standardError, as: UTF8.self))").read
                    )
                }
            }
            let sequential = try runs(["--name=sequential", "--rw=read", "--bs=1m", "--iodepth=8", "--numjobs=1"]) {
                $0.bandwidth
            }
            print("fio read 1 MiB in order at \(sequential.map { String(format: "%.2f", $0 / 1e9) }) GB/s.")
            #expect((sequential.max() ?? 0) >= 1.5e9, "\(sequential)")
            let random = try runs([
                "--name=random", "--rw=randread", "--bs=4k", "--iodepth=8", "--numjobs=4", "--group_reporting",
            ]) { $0.iops }
            print("fio read 4 KiB at random at \(random.map { Int($0) }) IOPS.")
            // WE-04's criterion, what the platform reaches: Debug builds get 67,000 to 86,000 on the development
            // machine while the host is quiet (ADR-0046).
            #expect((random.max() ?? 0) >= 60_000, "\(random)")
            try environment.run(environment.cli, "vm", "exec", name, "--", "cmd.exe", "/c", "del C:\\osmates-fio.dat")
        }

        func sha256(of file: String, in name: String, _ environment: IntegrationEnvironment) throws -> String {
            try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "(Get-FileHash -Algorithm SHA256 '\(file)').Hash.ToLower()")
        }

        // The size a screenshot of the machine has, as `vm screenshot` says it.
        func shownSize(of name: String, in environment: IntegrationEnvironment) throws -> String? {
            let file = environment.workDirectory.appending(path: "\(name)-size.png")
            defer { try? FileManager.default.removeItem(at: file) }
            let saved = try environment.run(environment.cli, "vm", "screenshot", name, "--output", file.path)
            return saved.firstMatch(of: /Saved (\d+ x \d+) screenshot/).map { String($0.output.1) }
        }

        // What a program on the user's desktop sees: the session's DPI in a system-aware thread, and the pointer.
        static let screenProbe = """
            Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class P { \
            public struct Point { public int X; public int Y; } \
            [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr c); \
            [DllImport("user32.dll")] public static extern uint GetDpiForSystem(); \
            [DllImport("user32.dll")] public static extern bool GetPhysicalCursorPos(out Point p); }'
            [void][P]::SetThreadDpiAwarenessContext([IntPtr]-2); $p = New-Object P+Point
            [void][P]::GetPhysicalCursorPos([ref]$p); "$([P]::GetDpiForSystem()) $($p.X),$($p.Y)"
            """

        func screenProbe(_ name: String, in environment: IntegrationEnvironment) throws -> String {
            try environment.guestOutput(
                name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command", Self.screenProbe
            ).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // WE-02, ADR-0044: the first logon gave the account 200%; the virtio GPU takes new sizes over MSI-X and Windows
        // shows them within a second, past the 16 MiB viogpudo starts with; the pointer stays where it is reported; a
        // size waits for the user's desktop at the login screen; a scale applies at the next sign-in.
        func checksTheDisplay(_ name: String, in environment: IntegrationEnvironment) async throws {
            #expect(try screenProbe(name, in: environment).hasPrefix("192 "), "the first logon's scale")
            let log = try environment.run(environment.cli, "vm", "logs", name, "--source", "worker")
            #expect(log.contains("with MSI-X and configuration vector"), "\(log.suffix(2000))")

            for (size, scale) in [("1600x1000", "1"), ("3840x2400", "1"), ("2880x1800", "2")] {
                let started = ContinuousClock.now
                let resized = try environment.run(environment.cli, "vm", "resize", name, size, "--scale", scale)
                let took = ContinuousClock.now - started
                #expect(resized.hasPrefix("Verified: The display shows"), "\(size): \(resized)")
                #expect(took < .seconds(1), "\(size) in \(took)")
                #expect(try shownSize(of: name, in: environment) == size.replacingOccurrences(of: "x", with: " x "))
                if size == "3840x2400" {
                    try environment.run(environment.cli, "vm", "move", name, "3000", "2000")
                    _ = try environment.run(environment.cli, "vm", "resize", name, "1600x1000", "--scale", "1")
                    let session = try MCPSession(cli: environment.cli)
                    defer { session.close() }
                    let position = try session.call(
                        "input_actions", ["vm": name, "actions": [["action": "cursor_position"]]])
                    let text = ((position["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }
                    #expect(text.joined().contains("X=1599, Y=999"), "\(text)")
                    #expect(try screenProbe(name, in: environment).hasSuffix(" 1599,999"), "Windows' pointer")
                }
            }
            #expect(
                try environment.run(environment.cli, "vm", "info", name).contains("Display 2880 x 1800 at scale 2"))

            // At the login screen nobody's desktop takes a mode; the change waits for the next sign-in, which sets the
            // mode and the scale on the user's desktop. A login screen that starts after it may show the size itself.
            _ = try? environment.exec(name, ["shutdown.exe", "/l"], options: ["--desktop"])
            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    try environment.run(environment.cli, "vm", "info", name).contains("Screen: the login screen shows")
                }, "the login screen")
            let waiting = try environment.run(environment.cli, "vm", "resize", name, "2560x1600", "--scale", "2")
            #expect(waiting.hasPrefix("Unverified") && waiting.contains("no user's desktop"), "\(waiting)")
            #expect(waiting.contains("draws at a new scale from the sign-in after that"), "\(waiting)")
            let signedIn = try environment.run(environment.cli, "vm", "sign-in", name)
            #expect(signedIn.hasPrefix("Verified"), "\(signedIn)")
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.run(environment.cli, "vm", "logs", name, "--source", "worker")
                        .contains("Display 2560 x 1600 at scale 2: display/set in")
                }, "display/set on the user's desktop")
            #expect(try shownSize(of: name, in: environment) == "2560 x 1600")
            #expect(try screenProbe(name, in: environment).hasPrefix("192 "))
        }

        // ADR-0048: the person's pause holds Windows for 30 seconds. A snapshot without memory meanwhile skips the
        // guest's flush and is crash-consistent; once the machine resumes, its clock is set and the agent answers.
        func checksThePause(_ name: String, in environment: IntegrationEnvironment) async throws {
            let now = "[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()"
            let mark = try marksTheSource(name, in: environment)
            try environment.run(environment.cli, "vm", "pause", name)
            let started = ContinuousClock.now
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "paused")
            #expect(ContinuousClock.now - started < .seconds(10), "a paused guest is not asked to flush")
            try await Task.sleep(for: .seconds(30))
            try environment.run(environment.cli, "vm", "resume", name)

            #expect(
                try await environment.eventually(timeout: .seconds(10)) {
                    let guest = try #require(
                        Double(try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", now)))
                    return abs(guest / 1000 - Date.now.timeIntervalSince1970) < 2
                }, "Get-Date after the resume")
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let snapshots = try decoder.decode(
                [SnapshotRecord].self,
                from: Data(environment.run(environment.cli, "snapshot", "list", name, "--json").utf8))
            #expect(snapshots.first { $0.name == "paused" }?.isCrashConsistent == true)
            try environment.run(environment.cli, "snapshot", "delete", name, "paused")
            // Without a load: the agent's answer within 10 seconds of the resume is the check above.
            try await checksTheSource(
                name, since: mark, loaded: false, after: "the pause's snapshot and its deletion", in: environment)
        }

        static func digest(of file: URL) throws -> SHA256.Digest {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var hash = SHA256()
            while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty {
                hash.update(data: chunk)
            }
            return hash.finalize()
        }

        // The firmware adds boot options for the network device and, through VirtioFsDxe, the virtio-fs device, which
        // stay behind Windows Boot Manager (ADR-0042, ADR-0043).
        func checksTheBootOrder(_ spec: VirtualMachineSpec, in environment: IntegrationEnvironment) {
            let boots = environment.console(of: spec).split(separator: "\n").filter {
                $0.contains("BdsDxe: ") || $0.contains(">>Start")
            }
            #expect(boots.first?.contains("BdsDxe: loading Boot") == true, "\(boots)")
            #expect(boots.allSatisfy { $0.contains("\"Windows Boot Manager\"") }, "\(boots)")
        }

        // What Windows says of Secure Boot, its certificate servicing and the TPM (ADR-0051).
        struct Trust: Decodable {
            var secureBoot: Bool
            var platformKey: String
            var signatureDatabase: String
            var availableUpdates: Int?
            var status: String?
            var capable: Int?
            var updated: Int
            var tpmPresent: Bool
            var tpmReady: Bool
            var tpmErrors: Int
        }

        static let trust = """
            $k = 'HKLM:\\SYSTEM\\CurrentControlSet\\Control\\SecureBoot'; \
            $s = Get-ItemProperty "$k\\Servicing" -ErrorAction SilentlyContinue; \
            $b = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime; $t = Get-Tpm; \
            [pscustomobject]@{secureBoot=(Confirm-SecureBootUEFI); \
            platformKey=[Text.Encoding]::ASCII.GetString((Get-SecureBootUEFI PK).Bytes); \
            signatureDatabase=[Text.Encoding]::ASCII.GetString((Get-SecureBootUEFI db).Bytes); \
            availableUpdates=(Get-ItemProperty $k -ErrorAction SilentlyContinue).AvailableUpdates; \
            status=$s.UEFICA2023Status; capable=$s.WindowsUEFICA2023Capable; \
            updated=@(Get-WinEvent -FilterHashtable @{LogName='System';Id=1808} -ErrorAction SilentlyContinue).Count; \
            tpmPresent=$t.TpmPresent; tpmReady=$t.TpmReady; \
            tpmErrors=@(Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='TPM';Id=15;StartTime=$b} \
            -ErrorAction SilentlyContinue).Count} | ConvertTo-Json -Compress
            """

        func trust(of name: String, in environment: IntegrationEnvironment) throws -> Trust {
            let output = try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", Self.trust)
            return try JSONDecoder().decode(Trust.self, from: Data(output.utf8))
        }

        // WE-11, WE-12: tpm.sys logs event 15 at every boot when the TPM has no physical presence interface (ADR-0051).
        func checksSecureBootAndTheTPM(_ name: String, in environment: IntegrationEnvironment) async throws {
            var trust = try trust(of: name, in: environment)
            #expect(trust.secureBoot && trust.platformKey.contains("Windows OEM Devices PK"), "\(trust)")
            for certificate in ["Windows UEFI CA 2023", "Microsoft UEFI CA 2023", "Microsoft Option ROM UEFI CA 2023"] {
                #expect(trust.signatureDatabase.contains(certificate), "\(certificate)")
            }
            #expect(trust.tpmPresent && trust.tpmReady && trust.tpmErrors == 0, "\(trust)")
            let task = "Start-ScheduledTask -TaskPath '\\Microsoft\\Windows\\PI\\' -TaskName 'Secure-Boot-Update'"
            // A store that already has every certificate reads Updated before the task has run; the task then clears
            // AvailableUpdates down to 0x4000 and logs 1808.
            let serviced = { (trust: Trust) in
                trust.status == "Updated" && trust.updated > 0 && ((trust.availableUpdates ?? 0) & ~0x4000) == 0
            }
            // The boot manager waits for a restart once the certificates are in: AvailableUpdates 0x4100.
            #expect(
                try await environment.eventually(timeout: .seconds(600)) {
                    _ = try? environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", task)
                    trust = try self.trust(of: name, in: environment)
                    return trust.availableUpdates == 0x4100 || serviced(trust)
                }, "\(trust)")
            if !serviced(trust) {
                _ = try? environment.exec(name, ["shutdown.exe", "/r", "/t", "0"])
                #expect(
                    try await environment.eventually(timeout: .seconds(300)) {
                        try environment.run(environment.cli, "vm", "info", name).contains(
                            "Screen: the login screen shows")
                    }, "the login screen after the servicing's restart")
                let signedIn = try environment.run(environment.cli, "vm", "sign-in", name)
                #expect(signedIn.hasPrefix("Verified"), "\(signedIn)")
                #expect(
                    try await environment.eventually(timeout: .seconds(300)) {
                        try showsTheDesktop(name, in: environment)
                    },
                    "the desktop after the servicing's restart")
                #expect(
                    try await environment.eventually(timeout: .seconds(300)) {
                        _ = try? environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", task)
                        trust = try self.trust(of: name, in: environment)
                        return serviced(trust)
                    }, "\(trust)")
            }
            #expect(trust.capable == 2 && trust.updated > 0, "\(trust)")
            #expect(trust.tpmReady && trust.tpmErrors == 0, "\(trust)")

            // WE-11: only the screenshot shows whether Windows Security marks Secure Boot green.
            try environment.run(
                environment.cli, "vm", "exec", name, "--desktop", "--", "cmd.exe", "/c", "start",
                "windowsdefender://devicesecurity")
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.screenText(of: name).contains("Secure boot is on")
                }, "Windows Security's Device security")
            let screenshot = environment.workDirectory.appending(path: "\(name)-device-security.png")
            defer { try? FileManager.default.removeItem(at: screenshot) }
            try environment.run(environment.cli, "vm", "screenshot", name, "--output", screenshot.path)
            Attachment.record(try Data(contentsOf: screenshot), named: screenshot.lastPathComponent)
            _ = try? environment.exec(name, ["taskkill.exe", "/f", "/im", "SecHealthUI.exe"])
        }

        // What BitLocker says of the system drive, its TPM protector's PCRs, and the TCG logs of measured boots.
        struct Encryption: Decodable {
            var protection: String
            var encrypted: Int
            var protectors: [String]
            var tpmProtector: String
            var bootLogs: Int
        }

        static let encryption = """
            $v = Get-BitLockerVolume -MountPoint C:; \
            [pscustomobject]@{protection=[string]$v.ProtectionStatus; encrypted=[int]$v.EncryptionPercentage; \
            protectors=@($v.KeyProtector | % { [string]$_.KeyProtectorType }); \
            tpmProtector=((manage-bde.exe -protectors -get C: -Type TPM) -join ' '); \
            bootLogs=@(Get-ChildItem C:\\Windows\\Logs\\MeasuredBoot -Filter *.log -ErrorAction SilentlyContinue | \
            ? Length -gt 0).Count} | ConvertTo-Json -Compress
            """

        // OOBE may have started device encryption already, without a protector; adding the TPM's turns it on.
        static let turnsOnBitLocker = """
            $v = Get-BitLockerVolume -MountPoint C:; \
            if ($v.VolumeStatus -eq 'FullyDecrypted') { \
            Enable-BitLocker -MountPoint C: -TpmProtector -UsedSpaceOnly -SkipHardwareTest | Out-Null } else { \
            if (-not @($v.KeyProtector | ? KeyProtectorType -eq 'Tpm').Count) { \
            Add-BitLockerKeyProtector -MountPoint C: -TpmProtector | Out-Null }; \
            Resume-BitLocker -MountPoint C: | Out-Null }
            """

        func encryption(of name: String, in environment: IntegrationEnvironment) throws -> Encryption {
            let output = try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", Self.encryption)
            return try JSONDecoder().decode(Encryption.self, from: Data(output.utf8))
        }

        // WE-12: BitLocker binds PCR 7 and 11 to Secure Boot when it can (ADR-0051).
        func checksBitLocker(_ name: String, in environment: IntegrationEnvironment) async throws {
            _ = try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", Self.turnsOnBitLocker)
            var encryption: Encryption?
            #expect(
                try await environment.eventually(timeout: .seconds(900)) {
                    encryption = try self.encryption(of: name, in: environment)
                    return encryption?.protection == "On" && encryption?.encrypted == 100
                }, "\(String(describing: encryption))")
            #expect(encryption?.protectors.contains("Tpm") == true, "\(String(describing: encryption))")
            let protector = encryption?.tpmProtector ?? ""
            #expect(
                protector.contains("7, 11") && protector.contains("Uses Secure Boot for integrity validation"),
                "\(protector)")
            #expect((encryption?.bootLogs ?? 0) > 0, "\(String(describing: encryption))")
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

        // What WMI and the power plan say of the battery and the AC adapter (ADR-0050).
        struct PowerSupply: Decodable {
            struct Device: Decodable {
                var id: String
                var status: String
            }

            var batteries: Int
            var charge: Int?
            var devices: [Device]
            var powerOnline: Bool?
            var designedCapacity: Int?
            var manufacturer: String?
            var serialNumber: String?
            var criticalAction: Int?
        }

        // WE-10: Windows binds the battery and the AC adapter with its inbox cmbatt and shows the Mac's charge and power,
        // or sees neither on a Mac without a battery; on battery it does nothing at the critical level.
        func checksThePowerSupply(_ name: String, id: VirtualMachineID, in environment: IntegrationEnvironment) throws {
            let script = """
                $b=@(Get-CimInstance Win32_Battery);\
                $d=@(Get-PnpDevice -PresentOnly | ? { $_.InstanceId -like 'ACPI\\PNP0C0A*' -or \
                $_.InstanceId -like 'ACPI\\ACPI0003*' } | \
                % { [pscustomobject]@{id=$_.InstanceId;status=[string]$_.Status} });\
                $s=@(Get-CimInstance -Namespace root/wmi BatteryStatus -ErrorAction SilentlyContinue);\
                $t=@(Get-CimInstance -Namespace root/wmi BatteryStaticData -ErrorAction SilentlyContinue);\
                $p=(Get-CimInstance -Namespace root/cimv2/power Win32_PowerPlan -Filter 'IsActive=True').InstanceID;\
                $c=@(Get-CimInstance -Namespace root/cimv2/power Win32_PowerSettingDataIndex | ? InstanceID -eq \
                ('Microsoft:PowerSettingDataIndex\\' + $p.Split('\\')[1] + \
                '\\DC\\{637ea02f-bbcb-4015-8e2c-a1c7b9c0b546}'));\
                [pscustomobject]@{batteries=$b.Count;charge=$b[0].EstimatedChargeRemaining;devices=$d;\
                powerOnline=$s[0].PowerOnline;designedCapacity=$t[0].DesignedCapacity;\
                manufacturer=$t[0].ManufactureName;serialNumber=$t[0].SerialNumber;\
                criticalAction=$c[0].SettingIndexValue}|ConvertTo-Json -Compress -Depth 3
                """
            let output = try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", script)
            let supply = try JSONDecoder().decode(PowerSupply.self, from: Data(output.utf8))
            #expect(supply.criticalAction == 0, "\(output)")
            guard let battery = HostPowerSource().battery() else {
                #expect(supply.batteries == 0 && supply.devices.isEmpty, "\(output)")
                return
            }
            #expect(supply.batteries == 1 && supply.devices.count == 2, "\(output)")
            #expect(supply.devices.allSatisfy { $0.status == "OK" }, "\(output)")
            #expect(abs((supply.charge ?? -10) - battery.charge) <= 1, "the Mac's \(battery.charge)%: \(output)")
            #expect(supply.powerOnline == battery.isOnExternalPower, "\(output)")
            #expect(supply.designedCapacity == 10_000 && supply.manufacturer == "OSMates", "\(output)")
            #expect(supply.serialNumber == id.deviceSerial(of: "battery/0"), "\(output)")

            let report = "C:\\Users\\Public\\battery.xml"
            _ = try environment.guestOutput(name, "powercfg.exe", "/batteryreport", "/xml", "/output", report)
            let listed = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "$r=@(([xml](Get-Content '\(report)')).BatteryReport.Batteries.Battery);"
                    + "[string]$r.Count+' '+$r[0].DesignCapacity+' '+$r[0].SerialNumber")
            #expect(listed == "1 10000 \(id.deviceSerial(of: "battery/0"))", "\(listed)")
        }

        // WE-10: WMI follows the adapter being pulled and put back within 5 seconds, on the Mac's clock.
        func followsTheAdapter(_ name: String, in environment: IntegrationEnvironment) async throws {
            try #require(HostPowerSource().battery()?.isOnExternalPower == true, "The adapter is to be in first.")
            let milliseconds = "[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()"
            let asked = Date()
            let guestTime = try #require(
                Double(try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", milliseconds)))
            let answered = Date()
            // How far the guest's clock is ahead of the Mac's, within half the round trip.
            let offset = guestTime / 1000 - (asked.timeIntervalSince1970 + answered.timeIntervalSince1970) / 2
            let sampling = "C:\\Users\\Public\\adapter-sampling"
            let loop = """
                $end=(Get-Date).AddSeconds(150); while ((Get-Date) -lt $end) { \
                \(milliseconds).ToString() + ' ' + @(Get-CimInstance -Namespace root/wmi BatteryStatus \
                -ErrorAction SilentlyContinue)[0].PowerOnline; \
                if (-not $sampled) { $sampled=New-Item -Force '\(sampling)' }; Start-Sleep -Milliseconds 250 }
                """
            let watched = Task.detached {
                try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", loop)
            }
            // The prompt waits for the first sample, so the loop's start does not count as the guest's delay.
            try #require(
                try await environment.eventually {
                    try environment.guestOutput(
                        name, "powershell.exe", "-NoProfile", "-Command", "Test-Path '\(sampling)'") == "True"
                }, "the guest did not start sampling")
            let (_, pulled) = try await IntegrationEnvironment.awaitAdapter(online: false, timeout: .seconds(50))
            let (_, plugged) = try await IntegrationEnvironment.awaitAdapter(online: true, timeout: .seconds(50))
            let samples = try await watched.value.split(whereSeparator: \.isNewline).compactMap { line in
                let fields = line.split(separator: " ")
                return fields.count == 2 ? Double(fields[0]).map { ($0 / 1000 - offset, fields[1] == "True") } : nil
            }
            let first = try #require(samples.first, "no sample")
            try #require(
                first.0 < pulled.timeIntervalSince1970,
                "the guest sampled first \(first.0 - pulled.timeIntervalSince1970) s after the adapter went out")
            for (online, instant) in [(false, pulled), (true, plugged)] {
                let seen = samples.first { $0.0 > instant.timeIntervalSince1970 && $0.1 == online }
                let delay = (seen?.0 ?? .infinity) - instant.timeIntervalSince1970
                print("Windows showed PowerOnline \(online) \(delay) s after macOS.")
                #expect(delay < 5, "\(samples.suffix(20))")
            }
        }

        @Test(.timeLimit(.minutes(120)))
        func installsWindowsAndLogsIn() async throws {
            let environment = try #require(environment)
            let iso = try #require(ProcessInfo.processInfo.environment["OSMATES_WINDOWS_ISO"])
            let name = "it-win-\(UUID().uuidString.prefix(6).lowercased())"
            let media = try Self.digest(of: URL(filePath: iso))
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
                        input: Self.password + "\n", timeout: .seconds(3600)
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
            // WE-13: the firmware's first boot was Setup's, from the answer disc, and the ISO is as it was (ADR-0051).
            let installation = environment.console(of: spec).split(whereSeparator: \.isNewline).filter {
                $0.contains("BdsDxe: starting")
            }
            #expect(
                installation.first?.contains("BdsDxe: starting Boot0080 \"Windows Setup\" from PciRoot(0x0)") == true,
                "\(installation)")
            #expect(try Self.digest(of: URL(filePath: iso)) == media)
            // WE-11: Setup's servicing may have added to db and dbx already (ADR-0051).
            let variables = try FirmwareVariableStore(image: Data(contentsOf: bundle.variableStore))
            let (global, images) = (SecureBoot.globalVariable, SecureBoot.imageSecurityDatabase)
            let platformKey = SecureBoot.certificates(in: variables["PK", global]?.data ?? Data())
            let keyExchangeKeys = Set(SecureBoot.certificates(in: variables["KEK", global]?.data ?? Data()))
            let database = Set(SecureBoot.certificates(in: variables["db", images]?.data ?? Data()))
            let revoked = Set(
                SecureBoot.digests(in: variables["dbx", images]?.data ?? Data()).map {
                    $0.digest.map { String(format: "%02x", $0) }.joined()
                })
            #expect(platformKey == [SecureBoot.platformKey.der])
            #expect(keyExchangeKeys.isSuperset(of: SecureBoot.keyExchangeKeys.map(\.der)))
            #expect(database.isSuperset(of: SecureBoot.signatureDatabase.map(\.der)))
            #expect(revoked.isSuperset(of: SecureBoot.revokedImages))

            // WG-01: a Windows machine the CLI makes shares both ways. Off for the run, so a click on its window
            // cannot put the guest's clipboard on the Mac's pasteboard.
            #expect(machine.clipboard == .both)
            try environment.run(environment.cli, "vm", "set", name, "--clipboard", "off")
            #expect(
                try environment.run(environment.cli, "vm", "info", name).contains("Clipboard: not shared with the Mac"))

            try environment.run(environment.cli, "vm", "start", name)

            // Setup's one automatic logon was cut short by the shutdown that ended it, so the first start logs in.
            func screen() throws -> String {
                try environment.screenText(of: name)
            }
            // The desktop, with the taskbar, is on the virtio GPU's display alone, at the size of the machine's
            // display: the answer file installed the GPU's driver and chose its display, 2880 x 1800 at scale 2 by
            // default. Opening the machine's window asks for no size (ADR-0048).
            #expect(machine.display == DisplaySpec(width: 2880, height: 1800, scale: 2))
            #expect(
                try await environment.eventually(timeout: .seconds(600)) { try showsTheDesktop(name, in: environment) },
                "the desktop did not appear")
            checksTheBootOrder(spec, in: environment)

            let screenshot = environment.workDirectory.appending(path: "\(name).png")
            defer { try? FileManager.default.removeItem(at: screenshot) }
            try environment.run(environment.cli, "vm", "screenshot", name, "--output", screenshot.path)
            let header = try Data(contentsOf: screenshot).prefix(24)
            let described = try environment.run(environment.cli, "vm", "info", name)
            let shown = try #require(described.firstMatch(of: /Display (\d+) x (\d+) at scale 2/), "\(described)")
            let size = [UInt32(shown.output.1), UInt32(shown.output.2)].compactMap { $0 }
            #expect(Array(header[16..<24]) == size.flatMap { withUnsafeBytes(of: $0.bigEndian, Array.init) }, "\(size)")

            // The agent that the answer file installed runs commands, tells the guest's address, and moves files.
            let version = try environment.run(environment.cli, "vm", "exec", name, "--", "cmd.exe", "/c", "ver")
            #expect(version.contains("Microsoft Windows"), "\(version)")
            // The first start after Setup binds NetKVM, whose address can come after the desktop.
            var info = ""
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    info = try environment.run(environment.cli, "vm", "info", name)
                    return info.contains(/Windows 11 Pro/) && info.contains(/192\.168\.\d+\.\d+/)
                }, "\(info)")
            try checksTheNetwork(name, macAddress: try #require(machine.network?.macAddress), in: environment)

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

            // FX-18: Windows shuts down through its agent, before the worker would stop the machine, also with its
            // display turned off and programs that refuse to close in the user's session and in session 0, and the
            // next start boots it again rather than resuming it: the first logon turned Fast Startup off (ADR-0043).
            // From the second start on, it asks for the password.
            let lastBoot = "(Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToFileTimeUtc()"
            let booted = try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", lastBoot)
            let refusing = ["powershell.exe", "-NoProfile", "-Command", Self.refusesToClose]
            _ = try detach(name, ["--desktop"], refusing, in: environment)
            let sessionZero = try detach(name, [], refusing, in: environment)
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try environment.guestOutput(
                        name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command",
                        "@(Get-Process powershell | ? MainWindowTitle -eq 'FX-18').Count") == "1"
                }, "the form on the desktop")
            #expect(
                try environment.run(environment.cli, "job", "status", sessionZero)
                    .trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(": running"), "the form in session 0")
            let crashes = try powerLog(PowerLog.crashes, of: name, in: environment)
            try await stopsWithTheDisplayOff(name, spec, in: environment)
            try environment.run(environment.cli, "vm", "start", name)
            // AG-15, AG-17: the agent sees the login screen, and signing in types the password from the Keychain.
            // The first boot's events have shown it already, so it is the screen now that tells.
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    try environment.run(environment.cli, "vm", "info", name).contains("Screen: the login screen shows")
                }, "the login screen")
            #expect(
                try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", lastBoot) != booted,
                "resumed from a hibernation")
            // FX-18: and at the login screen, nobody signed in, once the display has turned off there too.
            try await stopsWithTheDisplayOff(name, spec, in: environment)
            try environment.run(environment.cli, "vm", "start", name)
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    try environment.run(environment.cli, "vm", "info", name).contains("Screen: the login screen shows")
                }, "the login screen after a stop at it")
            try environment.run(
                environment.cli, "vm", "exec", name, "--", "powercfg.exe", "/change", "monitor-timeout-ac", "5")
            #expect(try powerLog(PowerLog.crashes, of: name, in: environment) == crashes, "a power cut")
            let initiators = try powerLog(PowerLog.shutdowns(2), of: name, in: environment)
                .split(whereSeparator: \.isNewline)
            #expect(
                initiators.count == 2 && initiators.allSatisfy { $0.lowercased().contains("osmates-agent.exe") },
                "\(initiators)")
            // WG-03: a desktop program is refused while nobody is signed in.
            expectsNotSignedIn(name, in: environment)
            let signedIn = try environment.run(environment.cli, "vm", "sign-in", name)
            #expect(signedIn.hasPrefix("Verified"), "\(signedIn)")
            #expect(
                try await environment.eventually(timeout: .seconds(300)) { try showsTheDesktop(name, in: environment) },
                "the password did not log in: \((try? screen()) ?? "")")
            #expect(try environment.run(environment.cli, "vm", "events", name).contains("is signed in"))
            #expect(try hardware(of: name, in: environment) == installed, "after a restart")
            try checksThePowerSupply(name, id: machine.id, in: environment)
            try await checksSecureBootAndTheTPM(name, in: environment)
            if IntegrationEnvironment.pullsAdapter {
                try await followsTheAdapter(name, in: environment)
            }
            try await checksTheDisplay(name, in: environment)
            try await checksThePause(name, in: environment)

            // WG-03: programs on the user's desktop, the architecture choice, and the job's lifetime.
            try checksTheDesktop(name, in: environment)
            try checksTheArchitecture(name, in: environment)
            try await checksTheLifetime(name, in: environment)
            // FX-19: the throwaway clone is taken while the machine writes, and deleted while it still does.
            var load = try await startsADiskLoad(in: name, environment)
            var mark = try marksTheSource(name, in: environment)
            try await checksADesktopRun(name, in: environment)
            try await checksTheSource(name, since: mark, loaded: true, after: "osmates run --desktop", in: environment)
            try stopsTheDiskLoad(load, in: name, environment)

            // AG-06: text in any layout arrives through the signed-in user's clipboard.
            try environment.run(environment.cli, "vm", "key", name, "cmd")
            try await Task.sleep(for: .seconds(2))
            try environment.run(environment.cli, "vm", "type", name, "notepad\n")
            try await Task.sleep(for: .seconds(5))
            try environment.run(environment.cli, "vm", "type", name, "--method", "paste", "Xin chào Việt Nam")
            #expect(
                try await environment.eventually(timeout: .seconds(30)) { try screen().contains("Xin chào") },
                "the pasted text")

            // WG-01: the guest's clipboard through the CLI, with nothing on the Mac's pasteboard.
            try await checksTheClipboard(name, in: environment)

            // WG-02: shares through virtio-fs, viofs and WinFsp.
            try await checksTheShares(name, in: environment)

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
            try measuresTheDisk(name, in: environment)
            // After the disk's measures, which encryption would slow; every start from here unlocks the drive.
            try await checksBitLocker(name, in: environment)

            // WG-04: keys by their places on German and Japanese layouts, through two restarts (ADR-0054).
            try await checksTheKeyboardLayouts(name, in: environment)

            // WG-03: the lock screen and signing out, last because signing out ends the session.
            try await checksLockAndSignOut(name, in: environment)

            // Right Control held and Scroll Lock pressed twice bugcheck Windows from the next boot on, which the last
            // step needs.
            try environment.run(
                environment.cli, "vm", "exec", name, "--", "reg.exe", "add",
                "HKLM\\SYSTEM\\CurrentControlSet\\Services\\kbdhid\\Parameters", "/v", "CrashOnCtrlScroll", "/t",
                "REG_DWORD", "/d", "1", "/f")

            // FX-18: without its agent, a Windows whose display is on shuts down at the press of the power button.
            let crashesBefore = try powerLog(PowerLog.crashes, of: name, in: environment)
            let agentStops = try environment.lastEvent(of: name)
            _ = try detach(
                name, [], ["powershell.exe", "-NoProfile", "-Command", "Start-Sleep 2; sc.exe stop OSMatesAgent"],
                in: environment)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.event("the guest agent stopped answering", of: name, after: agentStops) != nil
                }, "the agent's service did not stop")
            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually(timeout: .seconds(28)) {
                    try environment.status(of: spec)?.state == .stopped
                })
            #expect(try environment.event("stopping: Pressing the power button.", of: name, after: agentStops) != nil)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            #expect(try powerLog(PowerLog.crashes, of: name, in: environment) == crashesBefore, "a power cut")
            let pressed = try powerLog(PowerLog.shutdowns(1), of: name, in: environment)
            #expect(pressed.lowercased().contains("winlogon.exe"), "\(pressed)")

            // A snapshot of the running machine's disk, which the agent flushes Windows' cache for first; returning
            // to it boots the disk as it was, without the file written after it. The flush leaves the shares' drive
            // alone, whose service a flush of its volume would end (ADR-0043).
            let sharesService = "(Get-CimInstance Win32_Service -Filter \"Name='VirtioFsSvc'\").ProcessId"
            let serving = try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", sharesService)
            load = try await startsADiskLoad(in: name, environment)
            mark = try marksTheSource(name, in: environment)
            let snapshot = try environment.run(environment.cli, "snapshot", "create", name, "--name", "copied")
            #expect(!snapshot.contains("power cut"), "\(snapshot)")
            #expect(
                try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", sharesService)
                    == serving && serving != "0", "\(serving)")
            try await checksTheSource(name, since: mark, loaded: true, after: "a snapshot", in: environment)
            try stopsTheDiskLoad(load, in: name, environment)
            let marker = "C:\\Users\\Public\\after-snapshot.txt"
            try environment.run(environment.cli, "vm", "exec", name, "--", "cmd.exe", "/c", "echo after>\(marker)")
            try environment.run(environment.cli, "snapshot", "revert", name, "copied")
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    let listing = try environment.run(
                        environment.cli, "vm", "exec", name, "--", "cmd.exe", "/c", "dir /b C:\\Users\\Public")
                    return listing.contains("\(name).bin") && !listing.contains("after-snapshot.txt")
                }, "the reverted disk")
            // FX-19: the reverted disk's boot is the first write to it after a clone.
            mark = try marksTheSource(name, atItsBoot: true, in: environment)
            try await checksTheSource(name, since: mark, loaded: false, after: "a revert", in: environment)
            #expect(try hardware(of: name, in: environment) == installed, "after a revert")
            // WE-12: BitLocker unlocked the reverted drive by itself, with its TPM state reverted beside it.
            #expect(try encryption(of: name, in: environment).protection == "On")
            // ADR-0044: the machine starts with the display it had last, which Windows shows at the latest once
            // someone signs in; the login screen may show a mode Windows' display database keeps.
            let restarted = try MachineConfiguration.decode(Data(contentsOf: bundle.configuration))
            #expect(restarted.display == DisplaySpec(width: 2560, height: 1600, scale: 2))
            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    try environment.run(environment.cli, "vm", "info", name).contains("Screen: the login screen shows")
                }, "the login screen after a restart")
            let again = try environment.run(environment.cli, "vm", "sign-in", name)
            #expect(again.hasPrefix("Verified"), "\(again)")
            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    try shownSize(of: name, in: environment) == "2560 x 1600"
                }, "the size after a restart")

            // A clone is another machine to Windows. FX-19: it is taken, started, stopped and deleted while the source
            // writes.
            load = try await startsADiskLoad(in: name, environment)
            mark = try marksTheSource(name, in: environment)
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
            environment.delete(clone.name)
            #expect(try environment.virtualMachines().allSatisfy { $0.name != clone.name }, "the clone was not deleted")
            try await checksTheSource(
                name, since: mark, loaded: true, after: "vm clone and the clone's start, stop and deletion",
                in: environment)
            try stopsTheDiskLoad(load, in: name, environment)

            // A bugcheck from the keyboard leaves vCPUs inside the interrupts that stopped them, and the machine
            // restarts; each vCPU starts with its GIC CPU interface as at power-on, and Windows boots again.
            let crash = try session.call(
                "input_actions",
                [
                    "vm": name,
                    "actions": [
                        ["action": "key_down", "key": "rctrl"], ["action": "key", "text": "scrolllock"],
                        ["action": "key", "text": "scrolllock"], ["action": "key_up", "key": "rctrl"],
                    ],
                ])
            #expect(crash["isError"] as? Bool != true, "\(crash)")
            // Windows Error Reporting logs the bugcheck, 0xE2 for one from the keyboard, at the next boot.
            let keyboardBugchecks = """
                @(Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-WER-SystemErrorReporting';\
                Id=1001} -ErrorAction SilentlyContinue | ? { $_.Properties[0].Value -like '0x000000e2*' }).Count
                """
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    (try? environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", keyboardBugchecks))
                        == "1"
                }, "Windows did not start again after its bugcheck")

            // WE-12: nothing measured names where the machine's files are, so BitLocker unlocks a moved bundle.
            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.status(of: spec)?.state == .stopped
                })
            let moved = MachineBundle(
                library: environment.workDirectory.appending(path: "\(name)-moved"), id: machine.id)
            try FileManager.default.createDirectory(
                at: moved.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: bundle.url, to: moved.url)
            defer {
                if (try? FileManager.default.moveItem(at: moved.url, to: bundle.url)) != nil {
                    try? FileManager.default.removeItem(at: moved.url.deletingLastPathComponent())
                }
            }
            let movedSpec = try MachineConfiguration.decode(Data(contentsOf: moved.configuration)).spec(in: moved)
            let specFile = moved.url.deletingLastPathComponent().appending(path: "spec.json")
            try JSONEncoder().encode(movedSpec).write(to: specFile)
            try environment.run(environment.cli, "vm", "start", specFile.path)
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    try environment.run(environment.cli, "vm", "info", name).contains("Screen: the login screen shows")
                }, "the login screen after the move")
            #expect(try encryption(of: name, in: environment).protection == "On")
            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.status(of: movedSpec)?.state == .stopped
                })
        }
    }
}
