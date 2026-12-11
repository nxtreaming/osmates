import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesIntegrationSupport
import OSMatesPlatform
import OSMatesTesting
import Synchronization
import Testing

// Windows 11 from Microsoft's ISO, or a clone of a base installed from it (ADR-0055).
extension IntegrationTests {
    @Suite(
        .enabled(
            if: WindowsRun.Settings.current.isEnabled,
            "Set OSMATES_WINDOWS_ISO, OSMATES_WINDOWS_BASE, OSMATES_WINDOWS_MACHINE or OSMATES_WINDOWS_MAKE_BASE."))
    struct Windows {
        let environment = IntegrationEnvironment.current
        static let password = "osmates-integration"

        // What WMI reads from the machine's SMBIOS tables (ADR-0039), and the processor as WMI and the registry give
        // it: every Win32_Processor's MaxClockSpeed and every CPU's ProcessorNameString and MIDR_EL1, `CP 4000`
        // (ADR-0096).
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
            var processorManufacturer: String
            var processorID: String
            var maxClockSpeeds: [Int]
            var processorNameStrings: [String]
            var midrs: [UInt64]
            var enabledCores: Int
            var memory: UInt64
        }

        // A program the agent names fails before anyone is signed in at the screen.
        func expectsNotSignedIn(_ name: String, in environment: IntegrationEnvironment) {
            let failure = environment.failure(["vm", "exec", name, "--desktop", "--", "whoami.exe"])
            #expect(failure?.contains("Nobody is signed in") == true, "\(failure ?? "it ran")")
            #expect(failure?.contains("vm sign-in") == true, "\(failure ?? "it ran")")
        }

        func detach(_ name: String, _ options: [String], _ argv: [String], in environment: IntegrationEnvironment)
            throws -> String
        {
            try environment.detach(name, argv, options: options)
        }

        // A program with unsaved work, whose window cancels its own closing.
        static let refusesToClose = """
            Add-Type -AssemblyName System.Windows.Forms; $f = New-Object System.Windows.Forms.Form; \
            $f.Text = 'Unsaved Work'; $f.Add_FormClosing({ $_.Cancel = $true }); [System.Windows.Forms.Application]::Run($f)
            """

        enum PowerLog {
            // Kernel-Power 41: a start after a stop that was not a shutdown.
            static let crashes = """
                @(Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-Kernel-Power';\
                Id=41} -ErrorAction SilentlyContinue).Count
                """
            // The newest Kernel-Power 566 since the boot, as NextSessionType, MonitorReason and its record number,
            // or "none". "1 12" once the power plan has turned the display off for idleness: 1 as measured, 12
            // IdleTimeout in the SDK. NextSessionType 0 once the display is on again.
            static let display = """
                $b = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime; \
                $e = Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-Kernel-Power';\
                Id=566;StartTime=$b} -MaxEvents 1 -ErrorAction SilentlyContinue; \
                if ($e) { $d = ([xml]$e.ToXml()).Event.EventData.Data; \
                ($d | ? Name -eq 'NextSessionType').'#text' + ' ' + ($d | ? Name -eq 'MonitorReason').'#text' + ' ' + \
                $e.RecordId } else { 'none' }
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

        // Once the power plan has turned the display off, a minute after the last input, `vm stop` has the
        // agent shut Windows down, without a press of the power button, which would only turn the display on.
        func stopsWithTheDisplayOff(_ run: WindowsRun, at screen: String) async throws {
            let (environment, name, spec) = (run.environment, run.name, try run.spec)
            // Windows kept a display a restarted explorer.exe woke on past its timeout, so the minute starts at a key.
            try environment.run(environment.cli, "vm", "key", name, "shift")
            var woken = ""
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    woken = try powerLog(PowerLog.display, of: name, in: environment)
                    return woken == "none" || woken.hasPrefix("0 ")
                }, "the display did not turn on: \(woken)")
            try environment.run(
                environment.cli, "vm", "exec", name, "--", "powercfg.exe", "/change", "monitor-timeout-ac", "1")
            #expect(
                try await environment.eventually(timeout: .seconds(150)) {
                    let display = try powerLog(PowerLog.display, of: name, in: environment)
                    return display.hasPrefix("1 12 ") && display != woken
                }, "the display did not turn off")
            let mark = try environment.lastEvent(of: name)
            try environment.run(environment.cli, "vm", "stop", name)
            let stopped = try await environment.eventually(timeout: .seconds(28)) {
                try environment.status(of: spec)?.state == .stopped
            }
            #expect(stopped, "the guest did not shut down \(screen) in 28 s")
            if !stopped {
                // The worker turns it off at the grace; the rest of the step goes on from there.
                try await run.waitUntilStopped()
            }
            #expect(
                try environment.event("stopping: Asking the guest agent to shut the guest down.", of: name, after: mark)
                    != nil)
            #expect(try environment.event("Pressing the power button", of: name, after: mark) == nil)
        }

        // Windows raises consent prompts of its own, as at the first sign-in, so a step looks only for one that shows
        // after event `start`. Returns that prompt's event once its screen is still, nil when none showed.
        func consentShows(
            after start: UInt64, in name: String, _ environment: IntegrationEnvironment
        ) async throws -> UInt64? {
            var shown: UInt64?
            _ = try await environment.eventually(timeout: .seconds(30)) {
                shown = try environment.event("a system prompt shows: elevation", of: name, after: start)
                return shown != nil
            }
            guard shown != nil else { return nil }
            // The event comes once consent.exe runs, which draws the prompt after that.
            _ = try? environment.run(environment.cli, "vm", "wait", name, "--until", "stable", "--timeout", "10")
            return shown
        }

        func answerConsent(
            shownAfter start: UInt64, with key: String, in name: String, _ environment: IntegrationEnvironment
        ) async throws -> UInt64? {
            guard let shown = try await consentShows(after: start, in: name, environment) else { return nil }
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

        // A desktop program runs as the user at the screen, with their profile, groups, folder and PATH; the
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
            let another = "osmates: Another account than the one the program names is signed in at \(name)'s screen: "
            let atScreen = other?.split(separator: "\n").first { $0.hasPrefix(another) }?.dropFirst(another.count)
            #expect(atScreen?.lowercased().contains("osmates") == true, "\(other ?? "it ran")")
            let unknown = environment.failure([
                "vm", "exec", name, "--desktop", "--user", "nosuchuser", "--", "whoami.exe",
            ])
            #expect(unknown?.contains("Windows has no account \"nosuchuser\"") == true, "\(unknown ?? "it ran")")
            let needsDesktop = environment.failure(["vm", "exec", name, "--user", "osmates", "--", "whoami.exe"])
            #expect(needsDesktop?.contains("desktop") == true, "\(needsDesktop ?? "it ran")")
        }

        // Defender's cloud protection can take the unsigned probes for unwanted software (os error 225), so they run
        // from a folder it leaves alone.
        static let probeFolder = "C:\\Users\\Public\\osmates-probes"

        // The machine type picks which code of a multi-architecture program runs. An Arm64X image is Arm64 by
        // default and Arm64EC under x64; an x64 image is x64; an image without the asked code fails with 216,
        // ERROR_EXE_MACHINE_TYPE_MISMATCH.
        func checksTheArchitecture(_ name: String, in environment: IntegrationEnvironment) throws {
            guard let probes = IntegrationEnvironment.archProbes else { return }
            let excluded = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "New-Item -ItemType Directory -Force '\(Self.probeFolder)' | Out-Null; "
                    + "try { Add-MpPreference -ExclusionPath '\(Self.probeFolder)' -ErrorAction Stop; 'excluded' } "
                    + "catch { \"Defender: $_\" }")
            print("Windows architecture probes in \(Self.probeFolder): \(excluded)")
            for probe in ["arch-probe-arm64x.exe", "arch-probe-x64.exe", "arch-probe-admin.exe"] {
                try environment.run(
                    environment.cli, "vm", "copy", probes.appending(path: probe).path, "\(name):\(Self.probeFolder)\\")
            }
            let arm64x = "\(Self.probeFolder)\\arch-probe-arm64x.exe"
            let x64 = "\(Self.probeFolder)\\arch-probe-x64.exe"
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

        // A signal, a timeout and job cancel end the whole job in the user's session from session 0; what a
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
            let admin = "\(Self.probeFolder)\\arch-probe-admin.exe"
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

        // ADR-0041: a throwaway clone boots to its login screen and is signed in with the password it kept. The
        // run stops the clone, which is deleted once its worker stops (ADR-0033).
        func checksADesktopRun(_ name: String, in environment: IntegrationEnvironment) async throws {
            let user = try environment.run(environment.cli, "run", name, "--desktop", "--", "whoami.exe")
            #expect(user.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasSuffix("\\osmates"), "\(user)")
            #expect(
                try await environment.eventually(timeout: .seconds(90)) {
                    try environment.virtualMachines().allSatisfy { !$0.name.hasPrefix("\(name)-run-") }
                }, "the throwaway clone was not deleted")
        }

        // Keep writes active while the host clones or deletes shared disk blocks. Record
        // the longest write of each second, timed on the guest's own counter, to writes.txt, with the counter at its
        // end in seconds.
        static let diskLoad = """
            $ErrorActionPreference = 'Stop'
            New-Item -ItemType Directory -Force C:\\osmates-load | Out-Null
            $p = 'C:\\osmates-load\\load.bin'
            $b = New-Object byte[] (1MB)
            (New-Object Random).NextBytes($b)
            $w = [Diagnostics.Stopwatch]::new()
            $c = [Globalization.CultureInfo]::InvariantCulture
            $hz = [Diagnostics.Stopwatch]::Frequency
            $worst = 0
            $at = ''
            $second = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
            while ($true) {
                $f = [IO.FileStream]::new($p, [IO.FileMode]::Create, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None, \
            1MB, [IO.FileOptions]::WriteThrough)
                for ($i = 0; $i -lt 256; $i++) {
                    $w.Restart()
                    $f.Write($b, 0, $b.Length)
                    $w.Stop()
                    $now = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
                    if ($now -ne $second) {
                        $t = "$second $([int]$worst) $at" + [Environment]::NewLine
                        [IO.File]::AppendAllText('C:\\osmates-load\\writes.txt', $t)
                        $second = $now
                        $worst = 0
                    }
                    if ($w.Elapsed.TotalMilliseconds -ge $worst) {
                        $worst = $w.Elapsed.TotalMilliseconds
                        $at = ([Diagnostics.Stopwatch]::GetTimestamp() / $hz).ToString('F3', $c)
                    }
                }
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

        // Through Win32_Process so that it outlives the agent's request. A step that threw, in this run or an earlier
        // one on the machine, may have left the script running, so that goes first, then `preparing`. Returns the
        // process identifier.
        func startsAProcess(
            _ script: String, preparing: String = "", in name: String, _ environment: IntegrationEnvironment
        ) throws -> String {
            let command = GuestCommand.powerShell(script)
            // Whole, as scripts may open alike; base64 has none of -like's wildcards.
            let encoded = try #require(command.last)
            let started = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "Get-CimInstance Win32_Process -Filter \"Name='powershell.exe'\" | "
                    + "? { $_.ProcessId -ne $PID -and $_.CommandLine -like '*\(encoded)*' } | % { "
                    + "$p = Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue; "
                    + "if ($p) { $p.Kill(); [void]$p.WaitForExit(60000) } }; \(preparing)"
                    + "$r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments "
                    + "@{CommandLine='\(command.joined(separator: " "))'}; "
                    + "\"$($r.ReturnValue) $($r.ProcessId)\"")
            return try #require(started.wholeMatch(of: /0 (\d+)/).map { String($0.output.1) }, "\(started)")
        }

        func startsADiskLoad(in name: String, _ environment: IntegrationEnvironment) async throws -> String {
            // A reverted disk may hold the folder of a load that ran when its snapshot was taken.
            let process = try startsAProcess(
                Self.diskLoad,
                preparing: "Remove-Item -Recurse -Force C:\\osmates-load -ErrorAction SilentlyContinue; ",
                in: name, environment)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.guestOutput(
                        name, "powershell.exe", "-NoProfile", "-Command", "Test-Path C:\\osmates-load\\loops.txt")
                        == "True"
                }, "the load made no pass")
            return process
        }

        // A killed process has its exit code at once, which Wait-Process goes by, and lets go of load.bin only when its
        // handle is signaled.
        func stopsTheDiskLoad(_ process: String, in name: String, _ environment: IntegrationEnvironment) throws {
            try environment.run(
                environment.cli, "vm", "exec", name, "--", "powershell.exe", "-NoProfile", "-Command",
                "$ErrorActionPreference = 'Stop'; $p = Get-Process -Id \(process); $null = $p.Handle; $p.Kill(); "
                    + "if (-not $p.WaitForExit(60000)) { throw 'the load did not end in 60 s' }; "
                    + "Remove-Item -Recurse -Force C:\\osmates-load")
        }

        // The disk load's pass that ends after the guest's clock reads now.
        func waitsForALoadPass(_ name: String, after trigger: String, in environment: IntegrationEnvironment)
            async throws
        {
            let now = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command", "[DateTime]::UtcNow.ToString('o')")
            let passed = """
                [DateTime]::Parse((Get-Content C:\\osmates-load\\loops.txt -Tail 1)) -gt [DateTime]::Parse('\(now)')
                """
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", passed) == "True"
                }, "the load stopped after \(trigger)")
        }

        // Record numbers only grow, while the guest's clock can run ahead or be set back.
        struct SourceMark {
            var time: String
            var starts: String
            var system: Int
            var application: Int
            var isBoot = false
        }

        // Kernel-General 12, one for each start: LastBootUpTime moves whenever the clock is set, as after a pause.
        static let starts = """
            @(Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-Kernel-General';Id=12} \
            -ErrorAction SilentlyContinue).Count
            """

        static let newestRecords = """
            @('System', 'Application') | % { $r = Get-WinEvent -LogName $_ -MaxEvents 1 -ErrorAction SilentlyContinue; \
            if ($r) { $r.RecordId } else { 0 } }
            """

        // A reverted machine's logs are its snapshot's: its boot's events follow this boot's start event in System,
        // and in Application the newest record of the mark taken before the snapshot.
        static let bootRecords = """
            (Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-Kernel-General';Id=12} \
            -MaxEvents 1).RecordId - 1; 0
            """

        func marksTheSource(
            _ name: String, bootedFrom snapshot: SourceMark? = nil, in environment: IntegrationEnvironment
        ) throws -> SourceMark {
            let time =
                snapshot == nil
                ? "[DateTime]::UtcNow.ToString('o')"
                : "(Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().ToString('o')"
            let records = snapshot == nil ? Self.newestRecords : Self.bootRecords
            let lines = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command", "\(time); \(Self.starts); \(records)"
            ).split(whereSeparator: \.isNewline).map(String.init)
            try #require(lines.count == 4, "\(lines)")
            return SourceMark(
                time: lines[0], starts: lines[1], system: try #require(Int(lines[2]), "\(lines)"),
                application: try snapshot?.application ?? #require(Int(lines[3]), "\(lines)"), isBoot: snapshot != nil)
        }

        // After a clone, a snapshot or a clone's deletion, which can hold the running machine's disk on the
        // host for tens of seconds, the machine answers within a minute, the load goes on, it started no more, and its
        // logs have no storage or NTFS event but the resets', no service that ended and no failed page-in (ADR-0052).
        // Other warnings and errors pass: Windows on the engine logs TPM 15, TPM-WMI and DCOM 10016 ones anyway.
        // Without resets, when the disk should never have stalled (ADR-0053).
        func checksTheSource(
            _ name: String, since mark: SourceMark, loaded: Bool, after trigger: String, allowsResets: Bool = true,
            in environment: IntegrationEnvironment
        ) async throws {
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.guestOutput(name, "cmd.exe", "/c", "ver").contains("Microsoft Windows")
                }, "the source after \(trigger)")
            if loaded {
                try await waitsForALoadPass(name, after: trigger, in: environment)
            }
            #expect(
                try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", Self.starts)
                    == mark.starts, "Windows started again after \(trigger)")
            let script = """
                $q = '*[System[(Level=1 or Level=2 or Level=3) and EventRecordID>{0}]]'; \
                $e = @(Get-WinEvent -LogName System -FilterXPath ($q -f \(mark.system)) -ErrorAction SilentlyContinue) + \
                @(Get-WinEvent -LogName Application -FilterXPath ($q -f \(mark.application)) \
                -ErrorAction SilentlyContinue); \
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
                    if allowsResets {
                        allowed["\(event[1]) \(id)", default: 0] += 1
                    } else {
                        failures.append(line)
                    }
                case ("System", "microsoft-windows-kernel-power", 41):
                    if !mark.isBoot { failures.append(line) }
                // Windows can report older crash dumps again; without a new boot, they are not from this boot.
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

        // A locked screen does not stop a desktop program, a disconnected session is not signed in, and signing
        // out ends the session's programs. A window opened while the screen is locked is on the user's desktop once it
        // is unlocked, behind the window that was active before the lock (ADR-0041).
        func checksLockAndSignOut(_ name: String, in environment: IntegrationEnvironment) async throws {
            try environment.run(
                environment.cli, "vm", "exec", name, "--desktop", "--", "rundll32.exe", "user32.dll,LockWorkStation")
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try environment.run(environment.cli, "vm", "info", name).contains("screen is locked")
                }, "the screen did not lock")
            // The agent answers for the lock before it asks the session helper (ADR-0058), and the failure's
            // line signs in at the lock screen (ADR-0104).
            let elements = environment.failure(["vm", "elements", name])
            let locked = [
                "\(name)'s screen is locked with ",
                " signed in, and the guest refuses the request until it is unlocked.",
                "To sign in to \(name): osmates vm sign-in \(name) --locked",
            ]
            #expect(locked.allSatisfy { elements?.contains($0) == true }, "\(elements ?? "it read the elements")")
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

        // ADR-0042: NetKVM, which the answer file put in the driver store, is attestation-signed and loads, as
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

        // ADR-0056: without OpenSSH Server, or with it stopped, `osmates ssh` gives Microsoft's commands, which
        // end by letting the firewall rule cover OSMates' network. After them the machine's key opens the
        // administrator's account, in a file only Administrators and SYSTEM may access, once however often ssh
        // connects. On a public network, the rule narrowed back to private ones times out with the line that widens it.
        // A machine with the server from an earlier run has it stopped and set to Manual first, so the step runs again.
        func checksSSH(_ run: WindowsRun) throws {
            let (environment, name) = (run.environment, run.name)
            let firewall = "Set-NetFirewallRule -Name OpenSSH-Server-In-TCP -Profile Any"
            let start = "Set-Service sshd -StartupType Automatic; Start-Service sshd; \(firewall)"
            let hasServer =
                try environment.guestOutput(
                    name, "powershell.exe", "-NoProfile", "-Command",
                    "$null -ne (Get-Service -Name sshd -ErrorAction SilentlyContinue)") == "True"
            let line: String
            if hasServer {
                _ = try environment.guestOutput(
                    name, "powershell.exe", "-NoProfile", "-Command",
                    "Stop-Service sshd; Set-Service sshd -StartupType Manual")
                run.note("OpenSSH Server was there from an earlier run, so the step stopped it")
                line = start
            } else {
                line = "Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0; \(start)"
            }
            #expect {
                _ = try environment.osmatesSSH(name, "whoami")
            } throws: { error in
                (error as? CommandFailure)?.output.contains("in an administrator PowerShell in \(name), run: \(line)")
                    == true
            }
            try IntegrationEnvironment.run(
                environment.cli, ["vm", "exec", name, "--", "powershell", "-NoProfile", "-Command", line],
                timeout: .seconds(1800))
            let profile = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "(Get-NetFirewallRule -Name OpenSSH-Server-In-TCP).Profile")
            #expect(profile == "Any", "\(profile)")
            let category = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command", "(Get-NetConnectionProfile).NetworkCategory")
            print("Windows counts OSMates' network as \(category).")

            let account = "\\" + WindowsBaseManifest.account
            for _ in 1...2 {
                let answer = try environment.osmatesSSHDirectly(name, "whoami")
                #expect(answer.lowercased().hasSuffix(account), "\(answer)")
            }
            let file = #"C:\ProgramData\ssh\administrators_authorized_keys"#
            let access = try environment.guestOutput(name, "icacls.exe", file)
            let entries = access.split(whereSeparator: \.isNewline).filter { $0.contains(":(") }
            #expect(entries.count == 2, "\(access)")
            #expect(access.contains(#"BUILTIN\Administrators:(F)"#) && access.contains(#"NT AUTHORITY\SYSTEM:(F)"#))
            let lines = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "@(Get-Content -LiteralPath '\(file)' | Where-Object { $_ -like '* osmates \(name)' }).Count")
            #expect(lines == "1", "the machine's key is added once")

            guard category == "Public" else { return }
            _ = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "Set-NetFirewallRule -Name OpenSSH-Server-In-TCP -Profile Private")
            // The firewall drops the direct path, and ssh goes through the guest agent within the dial's budget
            // and 10 s more, naming the path and the rule (ADR-0084).
            let started = ContinuousClock.now
            let through = try IntegrationEnvironment.finished(
                environment.cli, ["ssh", name, "--", "-o", "BatchMode=yes", "-n", "whoami"])
            let errors = String(decoding: through.errorData, as: UTF8.self)
            #expect(through.status == 0, "\(errors)")
            #expect(
                String(decoding: through.outputData, as: UTF8.self).lowercased().contains(account.lowercased()),
                "\(errors)")
            #expect(errors.contains("through its guest agent") && errors.contains(firewall), "\(errors)")
            #expect(ContinuousClock.now - started < SSHRoute.budget + .seconds(10))
            _ = try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", firewall)
            #expect(
                try environment.osmatesSSHDirectly(name, "whoami").lowercased().hasSuffix(account), "the direct path")
        }

        // A just-installed Windows is busy for a while, so the best of three fio runs counts (ADR-0046). One
        // more random run with every processor of the Mac busy at the default QoS keeps most of that: the engine's
        // vCPU and disk threads run at user-initiated (ADR-0070).
        func measuresTheDisk(_ name: String, in environment: IntegrationEnvironment) throws {
            let installer = try #require(IntegrationEnvironment.fioInstaller, "make integration sets OSMATES_FIO_MSI")
            // By its path: the agent's PATH predates the one the installer changed.
            let fio = "C:\\Program Files\\fio\\fio.exe"
            // A kept machine has it from an earlier run.
            if try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", "Test-Path '\(fio)'")
                != "True"
            {
                try environment.run(environment.cli, "vm", "copy", installer.path, "\(name):C:\\Users\\Public\\")
                try environment.run(
                    environment.cli, "vm", "exec", name, "--", "msiexec.exe", "/i",
                    "C:\\Users\\Public\\\(installer.lastPathComponent)", "/qn")
            }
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
            func runs(_ job: [String], times: Int = 3, _ value: (FioReport.Direction) -> Double) throws -> [Double] {
                try (1...times).map { _ in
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
            let randomJob = [
                "--name=random", "--rw=randread", "--bs=4k", "--iodepth=8", "--numjobs=4", "--group_reporting",
            ]
            let random = try runs(randomJob) { $0.iops }
            print("fio read 4 KiB at random at \(random.map { Int($0) }) IOPS.")
            // The platform baseline: Debug builds get 67,000 to 86,000 on the development
            // machine while the host is quiet (ADR-0046).
            #expect((random.max() ?? 0) >= 60_000, "\(random)")
            let loaded = try HostLoad.during { try runs(randomJob, times: 1) { $0.iops } }.first ?? 0
            print("With \(HostLoad.threads) busy threads on the Mac, fio read 4 KiB at random at \(Int(loaded)) IOPS.")
            #expect(loaded >= 0.7 * (random.max() ?? 0), "\(loaded) against \(random)")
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

        // ADR-0044: the first logon gave the account 200%; the virtio GPU takes new sizes over MSI-X and Windows
        // shows them within a second, past the 16 MiB viogpudo starts with; the pointer stays where it is reported; a
        // scale applies at the next sign-in. At the login screen and during an elevation prompt the agent's helper on
        // the Winlogon desktop sets the size (ADR-0190). A pointer action from a screenshot before a resize is refused
        // and leaves Windows' pointer where it was; one from a screenshot after it lands (ADR-0108).
        func checksTheDisplay(_ name: String, in environment: IntegrationEnvironment) async throws {
            #expect(try screenProbe(name, in: environment).hasPrefix("192 "), "the first logon's scale")
            // The worker logs every boot's drivers; the newest is Windows' own.
            let log = try environment.run(
                environment.cli, "vm", "logs", name, "--source", "worker", "--bytes", String(1 << 20))
            let ready = log.split(separator: "\n").last { $0.contains("The GPU's driver is ready") }
            #expect(ready?.contains("with MSI-X and configuration vector") == true, "\(log.suffix(2000))")
            let framed = try MCPSession(environment: environment, machine: name)
            defer { framed.close() }
            func frame() throws -> String {
                let text = MCPSession.text(of: try framed.call("screen_capture", ["vm": name]))
                return try #require(text.firstMatch(of: /frame_id ([0-9a-f]{8}-[0-9]+)/).map { String($0.output.1) })
            }
            func move(from frame: String) throws -> [String: Any] {
                try framed.call(
                    "input_actions",
                    ["vm": name, "frame_id": frame, "actions": [["action": "mouse_move", "coordinate": [100, 100]]]])
            }
            let before = try frame()

            for (size, scale) in [("1600x1000", "1"), ("3840x2400", "1"), ("2880x1800", "2")] {
                let started = ContinuousClock.now
                let resized = try environment.run(environment.cli, "vm", "resize", name, size, "--scale", scale)
                let took = ContinuousClock.now - started
                #expect(resized.hasPrefix("Verified: The display shows"), "\(size): \(resized)")
                #expect(took < .seconds(1), "\(size) in \(took)")
                #expect(try shownSize(of: name, in: environment) == size.replacingOccurrences(of: "x", with: " x "))
                if size == "1600x1000" {
                    let settled = try screenProbe(name, in: environment)
                    let refused = try move(from: before)
                    let error = (refused["structuredContent"] as? [String: Any])?["error"] as? [String: Any]
                    #expect(error?["code"] as? String == "frameOutdated", "\(MCPSession.text(of: refused))")
                    #expect(error?["kind"] as? String == "wrongInput")
                    #expect(try screenProbe(name, in: environment) == settled, "Windows' pointer stayed")
                    let moved = try move(from: try frame())
                    #expect(moved["isError"] as? Bool != true, "\(MCPSession.text(of: moved))")
                    #expect(try screenProbe(name, in: environment).hasSuffix(" 100,100"), "Windows' pointer")
                    framed.close()
                    #expect(
                        try await environment.eventually(timeout: .seconds(10)) {
                            (try? environment.run(environment.cli, "vm", "control", name))?.contains("No agent") == true
                        }, "the framed session's lease ended")
                }
                if size == "3840x2400" {
                    try environment.run(environment.cli, "vm", "move", name, "3000", "2000")
                    _ = try environment.run(environment.cli, "vm", "resize", name, "1600x1000", "--scale", "1")
                    let session = try MCPSession(environment: environment, machine: name)
                    defer { session.close() }
                    let position = try session.call(
                        "input_actions", ["vm": name, "actions": [["action": "cursor_position"]]])
                    let text = MCPSession.text(of: position)
                    #expect(text.contains("X=1599, Y=999"), "\(text)")
                    #expect(try screenProbe(name, in: environment).hasSuffix(" 1599,999"), "Windows' pointer")
                }
            }
            #expect(
                try environment.run(environment.cli, "vm", "info", name).contains("Display 2880 x 1800 at scale 2"))

            // At the login screen the Winlogon desktop's helper sets the mode; the next sign-in's display/set gives the
            // account the scale on the user's desktop.
            _ = try? environment.exec(name, ["shutdown.exe", "/l"], options: ["--desktop"])
            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    try environment.run(environment.cli, "vm", "info", name).contains("Screen: the login screen shows")
                }, "the login screen")
            let atLogin = try environment.run(environment.cli, "vm", "resize", name, "2560x1600", "--scale", "2")
            #expect(atLogin.hasPrefix("Verified: The display shows 2560 x 1600."), "\(atLogin)")
            #expect(try shownSize(of: name, in: environment) == "2560 x 1600")
            let signingIn = Date.now
            let signedIn = try environment.run(environment.cli, "vm", "sign-in", name)
            #expect(signedIn.hasPrefix("Verified"), "\(signedIn)")
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.workerLog(of: name, since: signingIn).contains {
                        $0.contains("Display 2560 x 1600 at scale 2: display/set in")
                    }
                }, "display/set on the user's desktop")
            #expect(try shownSize(of: name, in: environment) == "2560 x 1600")
            #expect(try screenProbe(name, in: environment).hasPrefix("192 "))

            // An elevation prompt refuses the user's helper the mode; the Winlogon desktop's helper sets it, and the
            // user's helper answers with the session's DPI.
            let asking = try environment.lastEvent(of: name)
            let prompt = try detach(
                name, ["--desktop"],
                ["powershell.exe", "-NoProfile", "-Command", "Start-Process winver.exe -Verb RunAs; Start-Sleep 120"],
                in: environment)
            let shown = try await consentShows(after: asking, in: name, environment)
            #expect(shown != nil, "RunAs raised no consent prompt")
            let atPrompt = try environment.run(environment.cli, "vm", "resize", name, "2880x1800", "--scale", "2")
            #expect(
                atPrompt.hasPrefix("Verified: The display shows 2880 x 1800. Windows draws at 200%."), "\(atPrompt)")
            #expect(try shownSize(of: name, in: environment) == "2880 x 1800")
            try environment.run(environment.cli, "vm", "key", name, "escape")
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try environment.event("the system prompt closed: elevation", of: name, after: shown ?? asking)
                        != nil
                }, "the prompt did not close")
            try environment.run(environment.cli, "job", "cancel", prompt)
            #expect(
                try environment.run(environment.cli, "vm", "info", name).contains("Display 2880 x 1800 at scale 2"))
        }

        // ADR-0048: the person's pause holds Windows for 30 seconds. A snapshot without memory meanwhile skips the
        // guest's flush and is crash-consistent; once the machine resumes, its clock is set and the agent answers.
        func checksThePause(_ name: String, in environment: IntegrationEnvironment) async throws {
            let now = "[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()"
            let mark = try marksTheSource(name, in: environment)
            try environment.run(environment.cli, "vm", "pause", name)
            try environment.takesAPausedSnapshot(of: name, named: "paused")
            try await Task.sleep(for: .seconds(30))
            try environment.run(environment.cli, "vm", "resume", name)

            #expect(
                try await environment.eventually(timeout: .seconds(10)) {
                    let guest = try #require(
                        Double(try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", now)))
                    return abs(guest / 1000 - Date.now.timeIntervalSince1970) < 2
                }, "Get-Date after the resume")
            let decoder = PublishedJSON.decoder()
            let snapshots = try decoder.decode(
                [SnapshotDetails].self,
                from: Data(environment.run(environment.cli, "snapshot", "list", name, "--json").utf8)
            ).map(\.record)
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

        // tpm.sys logs event 15 at every boot when the TPM has no physical presence interface (ADR-0051).
        func checksSecureBootAndTheTPM(_ run: WindowsRun) async throws {
            let (environment, name) = (run.environment, run.name)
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
                try await run.showsTheDesktop()
                #expect(
                    try await environment.eventually(timeout: .seconds(300)) {
                        _ = try? environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", task)
                        trust = try self.trust(of: name, in: environment)
                        return serviced(trust)
                    }, "\(trust)")
            }
            #expect(trust.capable == 2 && trust.updated > 0, "\(trust)")
            #expect(trust.tpmReady && trust.tpmErrors == 0, "\(trust)")

            // Only the screenshot shows whether Windows Security marks Secure Boot green.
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
            var volume: String
            var protectors: [String]
            var tpmProtector: String
            var bootLogs: Int
        }

        static let encryption = """
            $v = Get-BitLockerVolume -MountPoint C:; \
            [pscustomobject]@{protection=[string]$v.ProtectionStatus; encrypted=[int]$v.EncryptionPercentage; \
            volume=[string]$v.VolumeStatus; protectors=@($v.KeyProtector | % { [string]$_.KeyProtectorType }); \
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

        // A clone's first start runs the driver set's pass when its record, read before the start as `recorded`,
        // named another set, and that pass restarts Windows once after its agent first answered (ADR-0114); a clone
        // already on the current set does not restart. Either way the account then signs in by itself (ADR-0055
        // point 1) and a desktop program runs.
        func settlesAfterItsFirstStart(
            _ name: String, after mark: UInt64, recorded: String?, in environment: IntegrationEnvironment
        ) async throws {
            let restarts = recorded != WindowsDriverSet.current.id
            let settled = try await environment.eventually(timeout: .seconds(600), every: .seconds(2)) {
                let events = try environment.events(of: name, after: mark)
                var since = events[...]
                if restarts {
                    guard let restarted = events.lastIndex(where: { $0.contains("the guest restarted") }) else {
                        return false
                    }
                    since = events[restarted...]
                }
                return since.contains { $0.contains(" is signed in") }
                    && (try? environment.guestOutput(name, options: ["--desktop"], "whoami.exe")) != nil
            }
            if !settled {
                let record = (try? environment.stored(name))?.windowsDrivers
                print(
                    "\(name)'s driver record: \(recorded ?? "none") before the start, "
                        + "\(record.map { "\($0.set) \($0.name)" } ?? "none") now, the current set "
                        + "\(WindowsDriverSet.current.id), so \(restarts ? "a restart" : "no restart") expected; "
                        + "events \((try? environment.events(of: name, after: mark)) ?? [])"
                )
                let worker = try? IntegrationEnvironment.finished(
                    environment.cli,
                    ["vm", "logs", name, "--source", "worker", "--bytes", "\(VirtualMachineSupervisor.maximumLog)"])
                Attachment.record(
                    worker.map { $0.output + $0.errors } ?? "vm logs did not run", named: "\(name)-worker.log")
                environment.keepTheScreen(of: name, as: "first-start")
            }
            try #require(
                settled,
                "the clone's first start \(restarts ? "restarts Windows, " : "")signs in and runs a desktop program")
        }

        func turnsBitLockerOn(_ name: String, in environment: IntegrationEnvironment) async throws -> Encryption? {
            _ = try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", Self.turnsOnBitLocker)
            var encryption: Encryption?
            #expect(
                try await environment.eventually(timeout: .seconds(900)) {
                    encryption = try self.encryption(of: name, in: environment)
                    return encryption?.protection == "On" && encryption?.encrypted == 100
                }, "\(String(describing: encryption))")
            return encryption
        }

        // BitLocker binds PCR 7 and 11 to Secure Boot when it can (ADR-0051).
        func checksBitLocker(_ name: String, in environment: IntegrationEnvironment) async throws {
            let encryption = try await turnsBitLockerOn(name, in: environment)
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
                $s=Get-CimInstance Win32_ComputerSystem;$cs=@(Get-CimInstance Win32_Processor);$c=$cs[0];\
                $k=@(Get-ChildItem 'HKLM:\\HARDWARE\\DESCRIPTION\\System\\CentralProcessor'|\
                %{Get-ItemProperty $_.PSPath});\
                [pscustomobject]@{uuid=$p.UUID;identifyingNumber=$p.IdentifyingNumber;\
                biosSerialNumber=$b.SerialNumber;boardSerialNumber=(Get-CimInstance Win32_BaseBoard).SerialNumber;\
                chassisTypes=@((Get-CimInstance Win32_SystemEnclosure).ChassisTypes);biosVersion=$b.SMBIOSBIOSVersion;\
                smbiosVersion=[string]$b.SMBIOSMajorVersion+'.'+$b.SMBIOSMinorVersion;\
                manufacturer=$s.Manufacturer;model=$s.Model;family=$s.SystemFamily;\
                processor=$c.Name;processorManufacturer=$c.Manufacturer;processorID=$c.ProcessorId;\
                maxClockSpeeds=@($cs|%{$_.MaxClockSpeed});currentClockSpeeds=@($cs|%{$_.CurrentClockSpeed});\
                processorNameStrings=@($k|%{$_.ProcessorNameString});midrs=@($k|%{$_.'CP 4000'});\
                megahertz=@($k|%{$_.'~MHz'});enabledCores=$c.NumberOfEnabledCore;\
                memory=[uint64](Get-CimInstance Win32_PhysicalMemory|Measure-Object Capacity -Sum).Sum}|\
                ConvertTo-Json -Compress
                """
            let output = try environment.guestOutput(machine, "powershell.exe", "-NoProfile", "-Command", script)
            // CurrentClockSpeed and ~MHz are printed, not compared: Windows measures them (ADR-0096).
            print("The hardware \(machine) sees: \(output.trimmingCharacters(in: .whitespacesAndNewlines))")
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

        // Windows binds the battery and the AC adapter with its inbox cmbatt and shows the Mac's charge and power,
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

        // WMI follows the adapter being pulled and put back within 5 seconds, on the Mac's clock.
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

        // The body of each step of WindowsSuitePlan.steps, which says their order, kinds and needs.
        var bodies: [String: (WindowsRun) async throws -> Void] {
            [
                "install": { try installs($0) },
                "secure-boot-store": { try checksTheSecureBootStore($0) },
                "first-desktop": { try await showsTheFirstDesktop($0) },
                "agent": { try await checksTheAgent($0) },
                "agent-file": { try checksTheAgentFile($0) },
                "network": { run in
                    try checksTheNetwork(
                        run.name, macAddress: try #require(try run.configuration().network?.macAddress),
                        in: run.environment)
                },
                "ssh": { try checksSSH($0) },
                "forwards": { try await checksForwards($0) },
                "egress": { try await checksTheEgress($0) },
                "host-loopback": { try await checksTheHostBoundary($0) },
                "smbios": { try checksTheSMBIOS($0) },
                "processors": { try describesItsProcessors($0) },
                "clock": { try await checksTheRealTimeClock($0) },
                "device-ids": { try await checksTheDeviceIDs($0) },
                "windows-drivers": { try await installsTheDriverSet($0) },
                "file-copy": { try copiesAFile($0) },
                "workspace": { try await takesAWorkspaceInAndOut($0) },
                "agent-update": { try await replacesAnotherAgent($0) },
                "agent-silence": { try await outlivesAHeldAgent($0) },
                "agent-down": { try await answersWhileTheAgentIsStopped($0) },
                "stops": { try await stopsThroughTheAgent($0) },
                "diagnostics": { try await collectsDiagnostics($0) },
                "restarts": { try await restartsRepeatedly($0) },
                "power-supply": { try await followsThePowerSupply($0) },
                "secure-boot": { try await checksSecureBootAndTheTPM($0) },
                "display": { try await checksTheDisplay($0.name, in: $0.environment) },
                "graphics": { try await measuresTheGraphics($0) },
                "display-fallback": { try await fallsBackToTheFirmwareFramebuffer($0) },
                "basic-display": { try await startsOnTheBasicDisplay($0) },
                "sound": { try await checksTheSound($0) },
                "disc": { try await changesItsDisc($0) },
                "pause": { try await checksThePause($0.name, in: $0.environment) },
                "activity": { try await reportsActivity($0) },
                "host-sleep": { try await checksTheHostSleep($0) },
                "desktop-programs": { try await runsDesktopPrograms($0) },
                "desktop-run": { try await runsInAClone($0) },
                "paste": { try await pastes($0) },
                "audit": { try checksTheAuditTrail($0) },
                "recording": { try await recordsTheSession($0) },
                "clipboard": { try await checksTheClipboard($0) },
                "elements": { try await checksTheElements($0.name, in: $0.environment) },
                "guest-data": { try await checksGuestData($0) },
                "shares": { try await checksTheShares($0) },
                "shares-reads": { try await checksTheShareReads($0.name, in: $0.environment) },
                "share-events": { try await replaysTheMacsChanges($0) },
                "share-watch": { try await reportsTheReturnPathsAShareChanged($0) },
                "click": { try await showsAClick($0) },
                "wheel": { try await turnsTheWheelByParts($0) },
                "keyboard-wake": { try await wakesTheKeyboardAndTablet($0) },
                "typing": { try await typesIntoNotepad($0) },
                "idle-keys": { try await typesAfterAMinuteWithoutKeys($0) },
                "throughput": { try streams($0) },
                "disk": { try measuresTheDisk($0.name, in: $0.environment) },
                "trim": { try await returnsFreedSpace($0) },
                "disk-fragment": { try await fragmentsTheDisk($0) },
                "disk-snapshot": { try await takesASnapshot($0) },
                "disk-clone": { try await clonesTheRunningMachine($0) },
                "disk-clone-boot": { try await bootsTheCopy($0) },
                "disk-clone-delete": { try await deletesTheCopy($0) },
                "disk-desktop-run": { try await runsADesktopProgramInACopy($0) },
                "disk-snapshot-delete": { try await deletesASnapshot($0) },
                "disk-compact": { try await compactsTheDisk($0) },
                "restart-loop": { try await stopsARestartLoop($0) },
                "bitlocker": { try await encryptsTheDrive($0) },
                "firmware-update": { try await updatesTheFirmware($0) },
                "disk-grow": { try await growsTheDiskAndC($0) },
                "keyboard-layouts": { try await checksTheKeyboardLayouts($0) },
                "typing-layouts": { try await typesOnTheGuestsLayouts($0) },
                "lock-and-sign-out": { try await checksLockAndSignOut($0.name, in: $0.environment) },
                "power-button": { try await pressesThePowerButton($0) },
                "snapshot-revert": { try await revertsASnapshot($0) },
                "memory-snapshot": { try await revertsASnapshotWithMemory($0) },
                "memory-snapshot-loop": { try await revertsToMemoryInARow($0) },
                "guest-requests": { try await takesTheGuestsRequests($0) },
                "suspend": { try await suspendsAndResumes($0) },
                "settings-and-session": { try await changesHardwareAndUndoesASession($0) },
                "clone": { try await clonesWhileItWrites($0) },
                "keyboard-bugcheck": { try await bugchecksFromTheKeyboard($0) },
                "moved-bundle": { try await unlocksAMovedBundle($0) },
                "apps-only": { try await showsAppsInWindowsOfTheirOwn($0) },
                "install-choices": { try await installsTheChoices($0) },
                "servicing-stop": { try await stopsOverAStagedUpdate($0) },
            ]
        }

        func steps() throws -> [WindowsStep] {
            let bodies = self.bodies
            let ids = WindowsSuitePlan.steps.map(\.id)
            try #require(Set(bodies.keys) == Set(ids), "bodies \(bodies.keys.sorted()), steps \(ids)")
            return WindowsSuitePlan.steps.compactMap { info in
                bodies[info.id].map { WindowsStep(info: info, run: $0) }
            }
        }

        // From the ISO, from a clone of a base or on a kept clone, as the environment says (ADR-0055). Runs without the
        // disk steps took up to 65 minutes; they took 26 and 41 on a kept clone, their waits for a quiet host included,
        // which can add up to 30 (ADR-0053). Adding OpenSSH Server in `ssh` took 9 (ADR-0056). keyboard-wake waits 20
        // minutes without input (ADR-0059). `shares-reads` took 2 minutes, and up to 10 beside a busy host (ADR-0062).
        // servicing-stop stages an update on the machine and then on a clone, and starts both again (ADR-0060).
        // `typing` types 1000 characters eight times, about 5 minutes (ADR-0066). `restarts`, from the ISO, restarts
        // Windows 20 times, about 7 minutes (ADR-0018). One guest at a time: desktop-run, restart-loop, clone and
        // servicing-stop stop the machine before another starts. ISO runs of every step took up to 186
        // minutes, and `memory-snapshot-loop`, which only a run that names it takes, 35 to 50 more on a calm host and
        // longer under load (ADR-0064).
        @Test(
            .enabled(
                if: WindowsRun.Settings.current.checksAMachine,
                "Set OSMATES_WINDOWS_ISO, OSMATES_WINDOWS_BASE or OSMATES_WINDOWS_MACHINE."),
            .namesItsSteps, .timeLimit(.minutes(390)))
        func checksWindows() async throws {
            let environment = try #require(environment)
            let table = try steps()
            let ids = table.map(\.info.id)
            let selection = try WindowsRun.Settings.current.steps.map { try WindowsSuitePlan.select($0, from: ids) }
            let run = try await WindowsRun.prepare(in: environment)
            defer {
                environment.remove(Self.copy(of: run.name))
                if run.mode != .machine {
                    environment.remove(run.name)
                }
            }
            try await run.perform(table, selection: selection)
        }

        // make windows-base: installs a base from the ISO and never starts it, or names the one that matches the tree.
        @Test(
            .enabled(if: WindowsRun.Settings.current.makesABase, "Run with make windows-base."), .namesItsSteps,
            .timeLimit(.minutes(90)))
        func makesABase() async throws {
            let started = ContinuousClock.now
            let environment = try #require(environment)
            let iso = try #require(WindowsRun.Settings.current.iso, "make windows-base needs OSMATES_WINDOWS_ISO")
            let inputs = try await WindowsLibrary.inputs(iso: iso)
            let library = try WindowsLibrary.read(environment)
            let candidates = library.candidates(against: inputs, in: environment)
            let name: String
            switch WindowsBaseManifest.choice(for: inputs, among: candidates) {
            case .reuse(let base):
                library.retain(base, in: environment)
                let took = IntegrationBase.duration((ContinuousClock.now - started).seconds)
                print("Windows base: \(base) matches this tree and \(inputs.iso.name) (checked in \(took)).")
                return
            case .refuse(let base, let running) where running == base:
                Issue.record("\(base) runs, and the suite never stops a base: stop it, then run make windows-base.")
                return
            case .refuse(let base, let clone):
                Issue.record("\(base) is stale and its clone \(clone) runs: stop \(clone), then run make windows-base.")
                return
            case .make(let base, let replacing):
                if replacing, let old = candidates.first(where: { $0.name == base }) {
                    print("Windows: \(WindowsBaseManifest.staleLine(base, old.reasons))")
                    environment.delete(base)
                }
                name = base
            }

            let run = WindowsRun(environment: environment, mode: .iso, iso: iso, inputs: inputs, name: name)
            let report = try await run.perform(try steps(), selection: ["secure-boot-store"])
            guard report.passed, run.machine != nil else {
                environment.remove(name)
                return
            }
            let devices: [String]
            do {
                devices = try await devicesOfAFirstStart(of: name, in: environment)
            } catch {
                environment.remove(name)
                throw error
            }
            let bundle = try run.bundle
            let manifest = WindowsBaseManifest(
                name: name, madeAt: .now, tree: WindowsLibrary.tree(), inputs: inputs,
                files: try WindowsLibrary.stamps(of: bundle), devices: devices)
            try WindowsLibrary.write(manifest, to: bundle)
            try WindowsLibrary.read(environment).retain(name, in: environment)
            let files = try FileManager.default.contentsOfDirectory(
                at: bundle.url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
            let size = IntegrationBase.gigabytes(WindowsLibrary.allocatedBytes(of: files))
            Attachment.record(try manifest.encoded(), named: "windows-base.json")
            let took = IntegrationBase.duration((ContinuousClock.now - started).seconds)
            // Nothing starts a base, so its install worker has to have ended by itself (ADR-0063).
            let workers = environment.workers(of: try #require(run.machine).id)
            #expect(workers.isEmpty, "the base's install worker \(workers) still runs")
            print(
                "Windows base: made \(name) in \(took); it takes \(size) and lists \(devices.count) devices; "
                    + (workers.isEmpty ? "no worker left." : "its worker \(workers) still runs."))
        }

        // A throwaway clone's first start, which every clone of the base repeats, to the desktop and the agent: the
        // devices Windows lists then are the base's.
        func devicesOfAFirstStart(of base: String, in environment: IntegrationEnvironment) async throws -> [String] {
            let clone = "it-win-\(UUID().uuidString.prefix(6).lowercased())"
            let decoder = PublishedJSON.decoder()
            let made = try decoder.decode(
                MachineDetails.self,
                from: Data(
                    environment.run(environment.cli, "vm", "clone", base, clone, "--clipboard", "off", "--json").utf8))
            defer {
                environment.delete(clone)
                let left = environment.workers(of: made.id)
                #expect(left.isEmpty, "the first start's clone was deleted with its worker \(left) running")
            }
            // The 2D GPU, as the suite's clones have (ADR-0193).
            try environment.run(environment.cli, "vm", "set", clone, "--no-3d")
            try environment.run(environment.cli, "vm", "start", clone)
            try #require(
                try await environment.eventually(timeout: .seconds(600)) {
                    try showsTheDesktop(clone, in: environment)
                },
                "the desktop did not appear")
            try #require(
                try await environment.eventually(timeout: .seconds(300)) {
                    try environment.guestOutput(clone, "cmd.exe", "/c", "ver").contains("Microsoft Windows")
                },
                "the guest agent did not answer")
            let updates = try environment.events(of: clone).filter { $0.contains("updating the guest agent") }
            try #require(updates.isEmpty, "\(updates)")
            return try await WindowsLibrary.devices(of: clone, in: environment)
        }

        // MARK: - Steps

        // vm create from the ISO, and what only a creation shows: the bundle's files, Setup's discs gone, the firmware's
        // first boot from the answer disc, the ISO as it was and the CLI's clipboard default. The base's choices are
        // pinned, so that it is the same on any Mac (ADR-0115).
        func installs(_ run: WindowsRun) throws {
            let environment = run.environment
            let iso = try #require(run.iso)
            let media = try #require(run.inputs?.iso.sha256)
            let machine = try run.decoder.decode(
                MachineDetails.self,
                from: Data(
                    IntegrationEnvironment.run(
                        environment.cli,
                        [
                            "vm", "create", run.name, "--image", "windows", "--iso", iso.path, "--user",
                            WindowsBaseManifest.account, "--password-stdin", "--edition", "pro", "--region", "en-US",
                            "--keyboard", WindowsKeyboards.us, "--time-zone", WindowsTimeZones.utc, "--no-3d", "--json",
                        ],
                        input: Self.password + "\n", timeout: .seconds(3600)
                    ).utf8))
            try run.made(machine)
            #expect(machine.source?.windows == run.inputs?.iso.windows, "the pinned setup the base's manifest digests")
            // Setup's own shutdown ends the install worker before the machine joins the library (ADR-0063).
            #expect(environment.workers(of: machine.id).isEmpty, "the install worker outlived vm create")
            let bundle = try run.bundle
            #expect(machine.operatingSystem == .windows)
            // The installation's run wrote the clock at its stop (ADR-0065).
            for file in [
                bundle.configuration, bundle.rootDisk, bundle.firmwareCode, bundle.variableStore, bundle.realTimeClock,
            ] {
                #expect(FileManager.default.fileExists(atPath: file.path), "missing \(file.lastPathComponent)")
            }
            // Setup's discs, the answer file's password with them, are gone.
            for file in [bundle.installationMedia, bundle.answerFile] {
                #expect(!FileManager.default.fileExists(atPath: file.path), "left \(file.lastPathComponent)")
            }
            // The firmware's first boot was Setup's, from the answer disc, and the ISO is as it was (ADR-0051).
            let installation = environment.console(of: try run.spec).split(whereSeparator: \.isNewline).filter {
                $0.contains("BdsDxe: starting")
            }
            #expect(
                installation.first?.contains("BdsDxe: starting Boot0080 \"Windows Setup\" from PciRoot(0x0)") == true,
                "\(installation)")
            #expect(try WindowsLibrary.sha256(of: iso) == media)

            // A Windows machine the CLI makes shares both ways. Off for the run, so a click on its window
            // cannot put the guest's clipboard on the Mac's pasteboard.
            #expect(machine.clipboard == .both)
            try environment.run(environment.cli, "vm", "set", run.name, "--clipboard", "off")
        }

        // Setup's servicing may have added to db and dbx already (ADR-0051).
        func checksTheSecureBootStore(_ run: WindowsRun) throws {
            let variables = try FirmwareVariableStore(image: Data(contentsOf: try run.bundle.variableStore))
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
        }

        // The first start after Setup signs in by itself: Setup's one automatic logon was cut short by the shutdown that
        // ended it. The desktop, with the taskbar, is on the virtio GPU's display alone, at the size of the machine's
        // display: the answer file installed the GPU's driver and chose its display, 2880 x 1800 at scale 2 by
        // default. Opening the machine's window asks for no size (ADR-0048). The first logon left no failed step, and
        // the account's password does not expire.
        func showsTheFirstDesktop(_ run: WindowsRun) async throws {
            let (environment, name) = (run.environment, run.name)
            #expect(
                try environment.run(environment.cli, "vm", "info", name).contains("Clipboard: not shared with the Mac"))
            try await run.start()
            #expect(try run.configuration().display == MachineTemplate.windows.display)
            #expect(
                try await environment.eventually(timeout: .seconds(600)) { try showsTheDesktop(name, in: environment) },
                "the desktop did not appear")
            checksTheBootOrder(try run.spec, in: environment)

            let screenshot = environment.workDirectory.appending(path: "\(name).png")
            defer { try? FileManager.default.removeItem(at: screenshot) }
            try environment.run(environment.cli, "vm", "screenshot", name, "--output", screenshot.path)
            let header = try Data(contentsOf: screenshot).prefix(24)
            let described = try environment.run(environment.cli, "vm", "info", name)
            let shown = try #require(described.firstMatch(of: /Display (\d+) x (\d+) at scale 2/), "\(described)")
            let size = [UInt32(shown.output.1), UInt32(shown.output.2)].compactMap { $0 }
            #expect(Array(header[16..<24]) == size.flatMap { withUnsafeBytes(of: $0.bigEndian, Array.init) }, "\(size)")

            // Every step of the first logon passed, so nothing held Setup's shutdown back, and the account's password
            // never expires (ADR-0072).
            let record = WindowsFirstLogon.record
            #expect(
                try environment.guestOutput(name, "cmd.exe", "/c", "if exist \(record) (type \(record)) else echo none")
                    == "none")
            #expect(
                try environment.guestOutput(
                    name, "powershell.exe", "-NoProfile", "-Command",
                    "'[' + (Get-LocalUser -Name '\(WindowsBaseManifest.account)').PasswordExpires + ']'") == "[]")

            // The creation recorded the set the first logon installed: no snapshot and no pass at this first start,
            // once a command has waited for the agent (ADR-0114).
            if run.isFresh {
                _ = try environment.guestOutput(name, "cmd.exe", "/c", "ver")
                #expect(try run.configuration().windowsDrivers?.isSetup == true)
                #expect(
                    try environment.run(environment.cli, "vm", "info", name).contains(
                        "Windows drivers: \(WindowsDriverSet.current.name), since setup."))
                #expect(try environment.event("installing Windows drivers", of: name, after: run.eventsBefore) == nil)
                #expect(try snapshotRecords(of: name, in: run).allSatisfy { $0.origin.kind != .beforeDrivers })
            }
        }

        // The agent runs commands and tells the guest's address. From the ISO it is the build the answer disc carried,
        // the app's; a clone of a base made with another build gets the app's at its first connect (ADR-0040).
        func checksTheAgent(_ run: WindowsRun) async throws {
            let (environment, name) = (run.environment, run.name)
            let version = try environment.run(environment.cli, "vm", "exec", name, "--", "cmd.exe", "/c", "ver")
            #expect(version.contains("Microsoft Windows"), "\(version)")
            // The first start after Setup binds NetKVM, whose address can come after the desktop.
            var info = ""
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    info = try environment.run(environment.cli, "vm", "info", name)
                    return info.contains(/Windows 11 Pro/) && info.contains(/192\.168\.\d+\.\d+/)
                }, "\(info)")
            let updates = try environment.events(of: name, after: run.eventsBefore).compactMap { line in
                line.range(of: "updating the guest agent").map { String(line[$0.lowerBound...]) }
            }
            if run.isFresh {
                #expect(updates.isEmpty, "\(updates)")
            } else if let update = updates.last {
                run.note("\(run.madeHere ? "the base's" : "its") agent was replaced, \(update)")
            }
        }

        // What Windows, Defender and Code Integrity make of the installed agent (ADR-0089).
        static let agentFile = """
            $file = 'C:\\Program Files\\OSMates\\osmates-agent.exe'
            $v = (Get-Item -LiteralPath $file).VersionInfo
            'version|' + (@($v.ProductName, $v.ProductVersion, $v.FileVersion, $v.OriginalFilename, $v.CompanyName) -join '|')
            'sha256|' + (Get-FileHash -LiteralPath $file).Hash.ToLower()
            $s = Get-AuthenticodeSignature -LiteralPath $file
            $signer = ''
            $chain = $false
            if ($s.SignerCertificate) {
              $signer = $s.SignerCertificate.GetNameInfo('SimpleName', $false)
              $c = [System.Security.Cryptography.X509Certificates.X509Chain]::new()
              $null = $c.ChainPolicy.ApplicationPolicy.Add([System.Security.Cryptography.Oid]::new('1.3.6.1.5.5.7.3.3'))
              $chain = $c.Build($s.SignerCertificate)
            }
            'signature|' + $s.Status + '|' + $signer + '|' + [bool]$s.TimeStamperCertificate + '|' + $chain
            $policy = Get-ItemProperty 'HKLM:\\SYSTEM\\CurrentControlSet\\Control\\CI\\Policy' -ErrorAction SilentlyContinue
            'sac|' + $policy.VerifiedAndReputablePolicyState + '|' + (Get-MpComputerStatus).SmartAppControlState
            'policies|' + ((Get-WinEvent -FilterHashtable @{LogName='Microsoft-Windows-CodeIntegrity/Operational'; Id=3099} `
              -ErrorAction SilentlyContinue | % { if ($_.Message -match 'VerifiedAndReputable\\w*') { $Matches[0] } }) |
              Sort-Object -Unique) -join ','
            try { Start-MpScan -ScanType CustomScan -ScanPath $file -ErrorAction Stop; 'scan|done' } catch { 'scan|' + $_ }
            'threats|' + @(Get-MpThreatDetection | ? { $_.Resources -match 'osmates-agent' }).Count
            'blocks|' + @(Get-WinEvent -FilterHashtable @{LogName='Microsoft-Windows-CodeIntegrity/Operational'; Id=3077} `
              -ErrorAction SilentlyContinue | ? { $_.Message -match 'osmates-agent' }).Count
            """

        // The app's agent, named for the release, unsigned unless OSMATES_WINDOWS_AGENT_PUBLISHER says (ADR-0089).
        func checksTheAgentFile(_ run: WindowsRun) throws {
            let (environment, name) = (run.environment, run.name)
            let agent = try environment.guestAgent(for: .windows)
            let info = try #require(
                NSDictionary(contentsOf: environment.app.appending(path: "Contents/Info.plist")) as? [String: Any])
            let release = try #require(info["CFBundleShortVersionString"] as? String)
            let output = try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", Self.agentFile)
            var fields: [String: [String]] = [:]
            for line in output.split(whereSeparator: \.isNewline) {
                let parts = line.trimmingCharacters(in: .whitespaces).split(
                    separator: "|", omittingEmptySubsequences: false)
                if let key = parts.first {
                    fields[String(key)] = parts.dropFirst().map(String.init)
                }
            }
            #expect(
                fields["version"] == ["OSMates", release, agent.version, "osmates-agent.exe", "TablePro"],
                "\(output)")
            #expect(fields["sha256"] == [agent.sha256], "\(output)")
            if let publisher = IntegrationEnvironment.windowsAgentPublisher {
                #expect(fields["signature"] == ["Valid", publisher, "True", "True"], "\(output)")
            } else {
                #expect(fields["signature"] == ["NotSigned", "", "False", "False"], "\(output)")
            }
            #expect(fields["scan"] == ["done"] && fields["threats"] == ["0"], "\(output)")
            #expect(fields["blocks"] == ["0"], "\(output)")
            // On, Smart App Control blocks the unsigned agent; in evaluation Windows turns it on or off by itself later,
            // which the run reports (ADR-0089).
            let state = fields["sac"] ?? []
            #expect(state.first != "1", "Smart App Control is on: \(output)")
            let mode = ["0": "off", "1": "on", "2": "in evaluation"][state.first ?? ""] ?? "not set"
            let defender = state.dropFirst().first.flatMap { $0.isEmpty ? nil : $0 } ?? "no state from Defender"
            let policies = fields["policies"]?.first.flatMap { $0.isEmpty ? nil : $0 } ?? "none"
            run.note("Smart App Control \(mode) (\(defender)); Code Integrity loaded \(policies)")
        }

        // Windows sees the machine's identifier as its UUID, and the serial number made from it; the BIOS is
        // the firmware the machine was installed with. The processor is the one config.json names, its ID the
        // MIDR_EL1 and then zero, every CPU's `CP 4000` that MIDR_EL1, and its speed known (ADR-0096).
        func checksTheSMBIOS(_ run: WindowsRun) throws {
            let machine = try run.configuration()
            let installed = try hardware(of: run.name, in: run.environment)
            #expect(installed.uuid == machine.id.description, "\(installed)")
            #expect(installed.biosSerialNumber == machine.id.smbiosSerialNumber, "\(installed)")
            #expect(installed.chassisTypes == [1] && installed.smbiosVersion == "3.1")
            #expect(installed.biosVersion == (try #require(run.firmwareVersion)))
            #expect(
                [installed.manufacturer, installed.model, installed.family]
                    == ["OSMates", "Virtual Machine Arm64", "Virtual Machine"])
            #expect(installed.enabledCores == machine.cpuCount)
            #expect(installed.memory == machine.memorySize, "\(installed)")
            let processor = try #require(machine.processor, "config.json names the processor")
            #expect(installed.processor == processor.name && installed.processorManufacturer == processor.manufacturer)
            #expect(installed.processorID == String(format: "00000000%08X", processor.midr), "\(installed)")
            #expect(installed.processorNameStrings == Array(repeating: processor.name, count: machine.cpuCount))
            #expect(installed.midrs == Array(repeating: UInt64(processor.midr), count: machine.cpuCount))
            #expect(
                installed.maxClockSpeeds.count == 1 && installed.maxClockSpeeds.allSatisfy { $0 > 0 }, "\(installed)")
        }

        // ADR-0057: each present PCI, USB and display device without its instance, its service and its problem code.
        static let deviceIDs = """
            Get-PnpDevice -PresentOnly | ? { $_.InstanceId -match '^(PCI|USB|DISPLAY)\\\\' } | \
            % { ($_.InstanceId -replace '\\\\[^\\\\]*$') + '|' + $_.Service + '|' + [int]$_.ConfigManagerErrorCode }
            """

        // ADR-0057: each present COM port's instance and the description its bus reported, which the agent matches.
        static let serialPorts = """
            Get-PnpDevice -PresentOnly -Class Ports | % { $_.InstanceId + '|' + \
            ($_ | Get-PnpDeviceProperty -KeyName DEVPKEY_Device_BusReportedDeviceDesc).Data }
            """

        // ADR-0057: Windows sees the IDs of the table, which the test spells itself, with OSMates' subsystem on every
        // PCI function, and binds each device without a problem. Then the agent finds its port by the product string
        // alone: with the IDs the worker's test setting gives this machine, which only a Debug build reads, it answers
        // on a port Windows has not seen.
        func checksTheDeviceIDs(_ run: WindowsRun) async throws {
            let (environment, name) = (run.environment, run.name)
            let devices = try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", Self.deviceIDs)
                .split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            let functions = devices.filter { $0.hasPrefix("PCI\\") }
            #expect(functions.count == 6 && functions.allSatisfy { $0.contains("&SUBSYS_11011AF4&") }, "\(devices)")
            for device in [
                "PCI\\VEN_1B36&DEV_0008&SUBSYS_11011AF4&REV_00||0",
                "PCI\\VEN_1B36&DEV_000D&SUBSYS_11011AF4&REV_00|USBXHCI|0",
                "PCI\\VEN_1B36&DEV_0010&SUBSYS_11011AF4&REV_00|stornvme|0",
                "PCI\\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_01|VioGpuDod|0",
                "PCI\\VEN_1AF4&DEV_1041&SUBSYS_11011AF4&REV_01|netkvm|0",
                "PCI\\VEN_1AF4&DEV_105A&SUBSYS_11011AF4&REV_01|VirtioFsDrv|0",
                "USB\\VID_1209&PID_0001|HidUsb|0", "USB\\VID_1209&PID_0002|HidUsb|0",
                "USB\\VID_1209&PID_0006|HidUsb|0",
                "USB\\VID_1209&PID_0005|usbccgp|0", "USB\\VID_1209&PID_0005&MI_00|usbser|0",
                "USB\\VID_1209&PID_0004|usbccgp|0", "USB\\VID_1209&PID_0004&MI_00|usbaudio2|0",
                "DISPLAY\\OSM0001|monitor|0",
            ] {
                #expect(devices.contains(device), "\(device) in \(devices)")
            }
            #expect(devices.allSatisfy { $0.hasSuffix("|0") }, "a device with a problem: \(devices)")
            func serialPorts() throws -> [String] {
                try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", Self.serialPorts)
                    .split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            }
            let ports = try serialPorts()
            #expect(
                ports.contains {
                    $0.hasPrefix("USB\\VID_1209&PID_0005&MI_00\\") && $0.hasSuffix("|OSMates Serial Port")
                },
                "\(ports)")

            let defaults = URL(filePath: "/usr/bin/defaults")
            let (domain, key) = WindowsRun.testSerialPortIDs
            try environment.run(environment.cli, "vm", "stop", name)
            try await run.waitUntilStopped()
            try environment.run(
                defaults, "write", domain, key, "-dict-add", try run.configuration().id.description, "1209:000f")
            defer { _ = try? environment.run(defaults, "delete", domain, key) }
            try await run.startsAlone(name)
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    try environment.guestOutput(name, "cmd.exe", "/c", "ver").contains("Microsoft Windows")
                }, "the agent on a port of other IDs")
            let otherPorts = try serialPorts()
            #expect(
                otherPorts.contains {
                    $0.hasPrefix("USB\\VID_1209&PID_000F&MI_00\\") && $0.hasSuffix("|OSMates Serial Port")
                }, "\(otherPorts)")
            #expect(!otherPorts.contains { $0.hasPrefix("USB\\VID_1209&PID_0005&MI_00\\") }, "\(otherPorts)")
            // The next step starts the machine with its own IDs again.
            try environment.run(environment.cli, "vm", "stop", name)
            try await run.waitUntilStopped()
        }

        func copiesAFile(_ run: WindowsRun) throws {
            let (environment, name) = (run.environment, run.name)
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
            // What comes from the guest is quarantined, as a download is.
            #expect(QuarantineReading.isFromAGuest(returned))
            Quarantine.expectNone(file)
        }

        // ADR-0040: an agent of another protocol, installed as Setup installs one, is replaced with the app's. Its
        // `install` keeps it once it has answered the host's hello, which it refuses for the host's protocol.
        func replacesAnotherAgent(_ run: WindowsRun) async throws {
            let (environment, name) = (run.environment, run.name)
            let variants = try #require(IntegrationEnvironment.agentVariants)
            let variant = variants.appending(path: "osmates-agent-windows-arm64.exe")
            let old = try environment.variant(variant, for: .windows)
            let new = try environment.appAgent(for: .windows)
            let mark = try environment.lastEvent(of: name)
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
                    try environment.showsUpdate(of: name, from: old, to: new, after: mark)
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
            let file = environment.workDirectory.appending(path: "\(name)-after.bin")
            defer { try? FileManager.default.removeItem(at: file) }
            try Data(repeating: 0x5A, count: 1 << 20).write(to: file)
            try environment.run(environment.cli, "vm", "copy", file.path, "\(name):C:\\Users\\Public\\after.bin")
            #expect(try environment.guestOutput(name, "cmd.exe", "/c", "ver").contains("Microsoft Windows"))
        }

        // A debugger holds the agent's service for 45 s, or each of its threads where Windows refuses that.
        static let holdsTheAgent = """
            Add-Type -Namespace OSMates -Name Hold -MemberDefinition @'
            [DllImport("kernel32.dll", SetLastError = true)] public static extern bool DebugActiveProcess(uint pid);
            [DllImport("kernel32.dll", SetLastError = true)] public static extern bool DebugActiveProcessStop(uint pid);
            [DllImport("kernel32.dll", SetLastError = true)] public static extern bool DebugSetProcessKillOnExit(bool kill);
            [DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr OpenThread(uint access, bool inherit, uint id);
            [DllImport("kernel32.dll", SetLastError = true)] public static extern uint SuspendThread(IntPtr thread);
            [DllImport("kernel32.dll", SetLastError = true)] public static extern uint ResumeThread(IntPtr thread);
            [DllImport("kernel32.dll", SetLastError = true)] public static extern bool CloseHandle(IntPtr handle);
            '@
            Start-Sleep -Seconds 2
            $agent = [uint32](Get-Process osmates-agent | Where-Object SessionId -eq 0 | Select-Object -First 1).Id
            if ([OSMates.Hold]::DebugActiveProcess($agent)) {
              [OSMates.Hold]::DebugSetProcessKillOnExit($false) | Out-Null
              Write-Output 'debugger'
              Start-Sleep -Seconds 45
              [OSMates.Hold]::DebugActiveProcessStop($agent) | Out-Null
            } else {
              $held = @()
              $handles = @()
              do {
                $new = @((Get-Process -Id $agent).Threads | Where-Object { $held -notcontains $_.Id })
                foreach ($t in $new) {
                  $h = [OSMates.Hold]::OpenThread(0x0002, $false, [uint32]$t.Id)
                  if ($h -ne [IntPtr]::Zero) { [OSMates.Hold]::SuspendThread($h) | Out-Null; $held += $t.Id; $handles += ,$h }
                }
              } while ($new.Count -gt 0)
              Write-Output 'threads'
              Start-Sleep -Seconds 45
              foreach ($h in $handles) { [OSMates.Hold]::ResumeThread($h) | Out-Null; [OSMates.Hold]::CloseHandle($h) | Out-Null }
            }
            """

        static let agentProcess =
            "(Get-Process osmates-agent | Where-Object SessionId -eq 0 | Select-Object -First 1).Id"

        // A minute of ping outlives 45 s of a held agent, which never restarts; the job ends with ping's own
        // status and every reply (ADR-0071).
        func outlivesAHeldAgent(_ run: WindowsRun) async throws {
            let (environment, name) = (run.environment, run.name)
            let before = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command", Self.agentProcess)
            let mark = try environment.lastEvent(of: name)
            let ping = try detach(name, [], ["ping.exe", "-n", "61", "127.0.0.1"], in: environment)
            let hold = try detach(
                name, [], ["powershell.exe", "-NoProfile", "-Command", Self.holdsTheAgent], in: environment)
            let ended = try await environment.eventually(timeout: .seconds(300)) {
                let status = try environment.run(environment.cli, "job", "status", ping)
                return status.contains(": succeeded") || status.contains(": failed")
            }
            let status = try environment.run(environment.cli, "job", "status", ping)
            #expect(ended && status.contains(": succeeded"), "\(status)")
            let replies = try environment.run(environment.cli, "job", "output", ping)
                .split(whereSeparator: \.isNewline).filter { $0.hasPrefix("Reply from 127.0.0.1") }
            #expect(replies.count == 61, "\(replies.count) replies")
            print("Agent silence: the agent was held by \(try environment.run(environment.cli, "job", "output", hold))")
            #expect(
                try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", Self.agentProcess)
                    == before, "the agent restarted")
            let lost = try #require(try environment.event("the guest agent stopped answering", of: name, after: mark))
            #expect(try environment.event("connected", of: name, after: lost) != nil)
        }

        // With the agent's service stopped for two minutes, `vm exec` says so with exit 125 within 75 s, and
        // works once the service is back (ADR-0071).
        func answersWhileTheAgentIsStopped(_ run: WindowsRun) async throws {
            let (environment, name) = (run.environment, run.name)
            let mark = try environment.lastEvent(of: name)
            _ = try detach(
                name, [],
                [
                    "powershell.exe", "-NoProfile", "-Command",
                    "Start-Sleep -Seconds 2; Stop-Service OSMatesAgent; Start-Sleep -Seconds 120; Start-Service OSMatesAgent",
                ], in: environment)
            // A busy guest's PowerShell takes its time to stop the service.
            try #require(
                try await environment.eventually(timeout: .seconds(90)) {
                    try environment.event("the guest agent stopped answering", of: name, after: mark) != nil
                }, "the agent's service did not stop")
            let answered = try IntegrationEnvironment.finished(
                environment.cli, ["vm", "exec", name, "--", "cmd.exe", "/c", "ver"], timeout: .seconds(120))
            #expect(answered.status == 125, "\(answered.errors)")
            #expect(answered.took < .seconds(75), "\(answered.took)")
            #expect(answered.errors.contains("The guest agent has not answered for"), "\(answered.errors)")
            try await Task.sleep(for: .seconds(150) - answered.took)
            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    try environment.guestOutput(name, "cmd.exe", "/c", "ver").contains("Microsoft Windows")
                })
        }

        // Windows shuts down through its agent, before the worker would stop the machine, also with its
        // display turned off and programs that refuse to close in the user's session and in session 0, and the next
        // start boots it again rather than resuming it: the first logon turned Fast Startup off (ADR-0043). From the
        // second start on, it asks for the password.
        func stopsThroughTheAgent(_ run: WindowsRun) async throws {
            let (environment, name) = (run.environment, run.name)
            let started = try hardware(of: name, in: environment)
            let mark = try environment.lastEvent(of: name)
            let lastBoot = "(Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToFileTimeUtc()"
            let booted = try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", lastBoot)
            let refusing = ["powershell.exe", "-NoProfile", "-Command", Self.refusesToClose]
            _ = try detach(name, ["--desktop"], refusing, in: environment)
            let sessionZero = try detach(name, [], refusing, in: environment)
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try environment.guestOutput(
                        name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command",
                        "@(Get-Process powershell | ? MainWindowTitle -eq 'Unsaved Work').Count") == "1"
                }, "the form on the desktop")
            #expect(
                try environment.run(environment.cli, "job", "status", sessionZero)
                    .trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(": running"), "the form in session 0")
            let crashes = try powerLog(PowerLog.crashes, of: name, in: environment)
            try await stopsWithTheDisplayOff(run, at: "at the desktop")
            try await run.startsAlone(name)
            // The agent sees the login screen, and signing in types the password from the Keychain.
            // The first boot's events have shown it already, so it is the screen now that tells.
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    try environment.run(environment.cli, "vm", "info", name).contains("Screen: the login screen shows")
                }, "the login screen")
            #expect(
                try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", lastBoot) != booted,
                "resumed from a hibernation")
            // Also check shutdown with no signed-in user and the display off.
            try await stopsWithTheDisplayOff(run, at: "at the login screen")
            try await run.startsAlone(name)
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
            // A desktop program is refused while nobody is signed in.
            expectsNotSignedIn(name, in: environment)
            try refusedPasswordKeepsTheKeyboard(run)
            try await run.showsTheDesktop()
            #expect(try environment.event("is signed in", of: name, after: mark) != nil)
            #expect(try hardware(of: name, in: environment) == started, "after a restart")
        }

        // After a refused password LogonUI's OK has the keyboard, so the next sign-in types nothing (ADR-0145).
        func refusedPasswordKeepsTheKeyboard(_ run: WindowsRun) throws {
            let (environment, name) = (run.environment, run.name)
            try IntegrationEnvironment.run(environment.cli, ["vm", "password", name], input: "not-\(Self.password)\n")
            do {
                let refused = environment.failure(["vm", "sign-in", name])
                #expect(refused?.contains("Failed: ") == true, "\(refused ?? "it signed in")")
                let held = try environment.run(environment.cli, "vm", "sign-in", name)
                #expect(held.hasPrefix("Unverified: Nothing was typed: another control"), "\(held)")
                try environment.run(environment.cli, "vm", "key", name, "return")
            } catch {
                // A kept machine would otherwise start its next run with this password and LogonUI's message.
                _ = try? environment.run(environment.cli, "vm", "key", name, "return")
                _ = try? IntegrationEnvironment.run(
                    environment.cli, ["vm", "password", name], input: Self.password + "\n")
                throw error
            }
            try IntegrationEnvironment.run(environment.cli, ["vm", "password", name], input: Self.password + "\n")
        }

        // A clean stop through the agent, then `osmates diagnostics`: the guest part has that stop's 1074 and the
        // storage and service queries' headers, and no name of the clone, its computer or the person (ADR-0100 point 7).
        func collectsDiagnostics(_ run: WindowsRun) async throws {
            let (environment, name) = (run.environment, run.name)
            // A clone keeps its source's computer name, so the guest says what it is.
            let computer = try environment.guestOutput(name, "cmd.exe", "/c", "hostname")
            let query = "/q:*[System[(EventID=1074)]]"
            let earlier =
                Self.agentStops(
                    in: try environment.guestOutput(
                        name, ["wevtutil.exe", "qe", "System", "/rd:true", "/f:text", query, "/c:10"])
                ).max() ?? .distantPast
            try await environment.stopsAndWaits(name)
            try await run.startsAlone(name)
            _ = try environment.guestOutput(name, "cmd.exe", "/c", "ver")
            let id = try #require(try environment.virtualMachines().first { $0.name == name }?.id)
            let folder = environment.workDirectory.appending(path: "diagnostics-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let output = try environment.run(environment.cli, "diagnostics", name, "--output", folder.path, "--json")
            let result = try JSONDecoder().decode(DiagnosticsResult.self, from: Data(output.utf8))
            let scan = try ArchiveScan.scan(URL(filePath: result.fileName))
            #expect(scan.problems.isEmpty, "\(scan.problems)")
            let guest = try #require(scan.files["machines/\(id)/guest.log"], "\(result.leftOut)")
            #expect(guest.contains("== stornvme and disk errors and warnings, newest 50 =="))
            #expect(guest.contains("== Service Control Manager 7031 and 7034, newest 20 =="))
            #expect(
                Self.agentStops(in: guest).contains { $0 > earlier },
                "the step's own stop, after \(earlier): \(guest.prefix(2000))")
            #expect(!computer.isEmpty)
            for (path, text) in scan.files {
                #expect(!text.contains(name), "\(path) names the clone")
                #expect(!text.lowercased().contains(computer.lowercased()), "\(path) names the computer \(computer)")
                #expect(!text.contains(NSHomeDirectory()), "\(path) has the home folder")
            }
            #expect(scan.files["logs/osmates.log"]?.contains("Hypervisor.framework on this Mac:") == true)
        }

        // User32 1074 events the agent started, by their `Date:` in UTC, as `wevtutil /f:text` prints them.
        static func agentStops(in text: String) -> [Date] {
            text.components(separatedBy: "Event[")
                .filter { $0.contains("1074") && $0.lowercased().contains("osmates-agent.exe") }
                .compactMap { event in
                    event.firstMatch(of: /Date: (\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)/).flatMap {
                        try? Date.ISO8601FormatStyle().parse(String($0.1) + "Z")
                    }
                }
        }

        static let restarts = 20

        // Windows' restarts leave no active priority, so this checks the reset path, not the GIC's restore.
        func restartsRepeatedly(_ run: WindowsRun) async throws {
            let (environment, name, spec) = (run.environment, run.name, try run.spec)
            func starts() -> Int {
                environment.console(of: spec).split(whereSeparator: \.isNewline).count {
                    $0.contains("BdsDxe: starting Boot") && $0.contains("\"Windows Boot Manager\"")
                }
            }
            var seconds: [Double] = []
            for restart in 1...Self.restarts {
                let before = starts()
                let asked = ContinuousClock.now
                _ = try? environment.exec(name, ["shutdown.exe", "/r", "/t", "0"])
                guard try await environment.eventually(timeout: .seconds(120), { starts() > before }) else {
                    let screenshot = environment.workDirectory.appending(path: "\(name)-restart-\(restart).png")
                    defer { try? FileManager.default.removeItem(at: screenshot) }
                    if (try? environment.run(environment.cli, "vm", "screenshot", name, "--output", screenshot.path))
                        != nil, let image = try? Data(contentsOf: screenshot)
                    {
                        Attachment.record(image, named: screenshot.lastPathComponent)
                    }
                    let screen = (try? environment.screenText(of: name)) ?? "unread"
                    let console = environment.console(of: spec).suffix(300)
                    let detail = "the screen: \(screen); the console ends: \(console)"
                    Issue.record(
                        "restart \(restart) of \(Self.restarts): Windows Boot Manager did not start in 120 s; \(detail)"
                    )
                    // Off, the next step starts the machine instead of waiting on the firmware.
                    _ = try? environment.run(environment.cli, "vm", "stop", name, "--force")
                    try await run.waitUntilStopped()
                    return
                }
                seconds.append((ContinuousClock.now - asked).seconds)
                try #require(
                    try await environment.eventually(timeout: .seconds(300)) {
                        try environment.guestOutput(name, "cmd.exe", "/c", "ver").contains("Microsoft Windows")
                    }, "the guest agent did not answer after restart \(restart)")
            }
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    try environment.run(environment.cli, "vm", "info", name).contains("Screen: the login screen shows")
                }, "the login screen after the restarts")
            run.note(
                "Windows Boot Manager started \(Int(seconds.min() ?? 0)) to \(Int(seconds.max() ?? 0)) s after "
                    + "shutdown.exe in \(seconds.count) restarts")
        }

        func followsThePowerSupply(_ run: WindowsRun) async throws {
            try checksThePowerSupply(run.name, id: try run.configuration().id, in: run.environment)
            if IntegrationEnvironment.pullsAdapter {
                try await followsTheAdapter(run.name, in: run.environment)
            } else {
                run.note("the adapter part needs OSMATES_PULL_ADAPTER and a Mac with a battery")
            }
        }

        // Programs on the user's desktop, the architecture choice, and the job's lifetime, whose elevation part
        // runs the probe the architecture part copies.
        func runsDesktopPrograms(_ run: WindowsRun) async throws {
            try checksTheDesktop(run.name, in: run.environment)
            if IntegrationEnvironment.archProbes == nil {
                run.note("the architecture and elevation parts need OSMATES_ARCH_PROBES")
            }
            try checksTheArchitecture(run.name, in: run.environment)
            try await checksTheLifetime(run.name, in: run.environment)
        }

        // disk-desktop-run runs `osmates run` while the machine writes.
        func runsInAClone(_ run: WindowsRun) async throws {
            try await run.stops()
            try await run.keepsOneGuest(starting: nil)
            try await checksADesktopRun(run.name, in: run.environment)
        }

        // Text in any layout arrives through the signed-in user's clipboard. The number is this paste's, since
        // Notepad restores an earlier one's text.
        func pastes(_ run: WindowsRun) async throws {
            let (environment, name) = (run.environment, run.name)
            let number = String(Int.random(in: 100_000...999_999))
            defer {
                // Start's search keeps the text when the Enter came before Notepad was found.
                _ = try? environment.run(environment.cli, "vm", "key", name, "esc")
                _ = try? environment.exec(name, ["taskkill.exe", "/f", "/im", "Notepad.exe"])
            }
            try environment.run(environment.cli, "vm", "key", name, "cmd")
            try await Task.sleep(for: .seconds(2))
            try environment.run(environment.cli, "vm", "type", name, "notepad\n")
            try await Task.sleep(for: .seconds(5))
            try environment.run(environment.cli, "vm", "type", name, "--method", "paste", "Xin chào Việt Nam \(number)")
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try environment.screenText(of: name).split(separator: "\n").contains {
                        $0.contains("Xin chào") && $0.contains(number)
                    }
                }, "the pasted text")
        }

        // ADR-0098: after file-copy, desktop-run and paste on this clone, the trail has the copy's SHA-256, the paste's
        // characters, the throwaway run's clone from its creation to its deletion, the call that keeps the password
        // again and the size of an agent's clipboard text. No trail file holds the pasted text, the password or the
        // clipboard text.
        func checksTheAuditTrail(_ run: WindowsRun) throws {
            let (environment, name) = (run.environment, run.name)
            // The password the clone already keeps, so that its sign-ins go on as before.
            try IntegrationEnvironment.run(environment.cli, ["vm", "password", name], input: Self.password + "\n")
            let clipped = "clip-\(Int.random(in: 100_000...999_999))"
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }
            let written = try session.call("vm_write_clipboard", ["vm": name, "text": clipped])
            #expect(written["isError"] as? Bool != true, "\(MCPSession.text(of: written))")
            let records = try environment.auditRecords(of: name)
            let copied = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
            #expect(
                records.contains {
                    $0.type == .job && $0.op == "transfer"
                        && $0.detail["sha256"]?.string == AuditDigest.sha256Hex(copied)
                }, "the file copy's SHA-256")
            #expect(
                records.contains { $0.op == "perform" && ($0.detail["pastedCharacters"]?.integer ?? 0) > 0 },
                "the paste's characters")
            #expect(
                records.contains { $0.type == .call && $0.op == "setPassword" && $0.by?.kind == .cli },
                "the password's call")
            #expect(
                records.contains {
                    $0.op == "setClipboard" && $0.tool?.name == "vm_write_clipboard"
                        && $0.detail["textBytes"] == AuditValue(clipped.utf8.count)
                }, "the clipboard text's size")
            for secret in ["Việt Nam", Self.password, clipped] {
                #expect(try !environment.trailContains(secret), "\(secret) is in the trail")
            }
            let run = try #require(
                records.last { $0.type == .job && $0.op == "run" && $0.detail["exitCode"] == 0 }, "the run's end")
            let clone = try #require(run.detail["clone"]?.string)
            let cloneRecords = try environment.auditRecords(of: clone)
            #expect(cloneRecords.contains { $0.op == "created" && $0.detail["ephemeral"] == true })
            #expect(cloneRecords.contains { $0.op == "deleted" })
        }

        // A window of the click's own on top, which repaints when clicked, so that the click needs no other step's.
        static let clickTarget = """
            Add-Type -AssemblyName System.Windows.Forms; $f = New-Object System.Windows.Forms.Form; \
            $f.Text = 'Click Target'; $f.TopMost = $true; $f.WindowState = 'Maximized'; $f.BackColor = 'White'; \
            $f.Add_Click({ $f.BackColor = if ($f.BackColor.Name -eq 'White') { 'Black' } else { 'White' } }); \
            [System.Windows.Forms.Application]::Run($f)
            """

        // A click shows in a new frame within 200 ms. Five more clicks, each on a still screen, are not checked. Each
        // click's time is split, from the signposts, into the input's delivery, the first changed frame's arrival in
        // the worker and the verify's return, on every run.
        func showsAClick(_ run: WindowsRun) async throws {
            let (environment, name) = (run.environment, run.name)
            let target = try detach(
                name, ["--desktop"], ["powershell.exe", "-NoProfile", "-Command", Self.clickTarget], in: environment)
            defer { _ = try? environment.run(environment.cli, "job", "cancel", target) }
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try environment.guestOutput(
                        name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command",
                        "@(Get-Process powershell | ? MainWindowTitle -eq 'Click Target').Count") == "1"
                }, "the window to click")
            var stream: SignpostStream?
            defer { stream?.stop() }
            do {
                stream = try SignpostStream(into: environment.workDirectory.appending(path: "\(name)-click.ndjson"))
                try await stream?.waitUntilLive()
            } catch {
                stream?.stop()
                stream = nil
                print("Click split: not recorded: \(error)")
            }
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }
            _ = try session.call("screen_wait", ["vm": name, "until": "stable", "screenshot": false])
            // The session's first change takes the lease and a snapshot of the disks, which the click should not time.
            _ = try session.call("control_acquire", ["vm": name])
            let left: [String: Any] = ["action": "left_click", "coordinate": [960, 600]]
            func milliseconds(_ duration: Duration) -> String { String(format: "%.0f ms", duration.seconds * 1000) }
            var clicks: [(took: Duration, said: String)] = []
            for index in 1...6 {
                if index > 1 {
                    _ = try? session.call("screen_wait", ["vm": name, "until": "stable", "screenshot": false])
                }
                let clicked = ContinuousClock.now
                let answer: [String: Any]?
                if index == 1 {
                    answer = try session.call("input_actions", ["vm": name, "actions": [left]])
                } else {
                    answer = try? session.call("input_actions", ["vm": name, "actions": [left]])
                }
                clicks.append((ContinuousClock.now - clicked, answer.map { MCPSession.text(of: $0) } ?? "no answer"))
            }
            let (latency, report) = clicks[0]
            print("Click: a new frame after \(milliseconds(latency)), host load \(Self.hostLoad()).")
            #expect(report.contains("Verified"), "\(report)")
            #expect(latency < .milliseconds(200), "a new frame after \(latency)")
            print(
                "Click latencies, host load \(Self.hostLoad()):\n"
                    + clicks.enumerated().map {
                        "\($0.offset + 1): \(milliseconds($0.element.took)), \($0.element.said)"
                    }
                    .joined(separator: "\n"))
            guard let stream else { return }
            stream.stop()
            do {
                let intervals = try stream.intervals().closed
                let calls = intervals.filter { $0.phase == "call" && $0.message == "input_actions" }
                if calls.count != clicks.count {
                    print("Click split: \(calls.count) input_actions calls in the signposts for \(clicks.count) clicks")
                }
                for (index, call) in calls.enumerated() {
                    let client = index < clicks.count ? milliseconds(clicks[index].took) : "unknown"
                    let split = InputLatency(call: call, among: intervals).map(String.init(describing:))
                    print("Click split \(index + 1): \(client) at the client; \(split ?? "no synthesize in \(call)")")
                }
            } catch {
                print("Click split: the signposts did not read: \(error)")
            }
        }

        // A program streams 1 GiB both ways, and files go in at 40 MB/s or more.
        func streams(_ run: WindowsRun) throws {
            let (environment, name) = (run.environment, run.name)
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
        }

        // After the disk's measures, which encryption would slow; every start from here unlocks the drive.
        // A machine of this tree's answer file never had device encryption: C: is fully decrypted and BitLocker-Driver
        // logged no 24641 until the step turns BitLocker on (ADR-0118). A kept clone may be older.
        func encryptsTheDrive(_ run: WindowsRun) async throws {
            let (environment, name) = (run.environment, run.name)
            let before = try encryption(of: name, in: environment)
            let starts = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "@(Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Microsoft-Windows-BitLocker-Driver'; "
                    + "Id=24641} -ErrorAction SilentlyContinue).Count")
            run.note(
                "before BitLocker: C: \(before.volume), \(before.encrypted)% encrypted, 24641 logged \(starts) times")
            if run.mode != .machine {
                #expect(before.volume == "FullyDecrypted" && before.protectors.isEmpty, "\(before)")
                #expect(starts == "0", "BitLocker-Driver 24641 before BitLocker was turned on")
            }
            try await checksBitLocker(name, in: environment)
            let disk = try run.bundle.rootDisk
            run.note(
                IntegrationBase.diskUse(
                    allocated: WindowsLibrary.allocatedBytes(of: [disk]),
                    unshared: run.isFresh ? nil : WindowsLibrary.unsharedBytes(of: disk)))
        }

        static let bugcheckSetting = "HKLM\\SYSTEM\\CurrentControlSet\\Services\\kbdhid\\Parameters"
        // When the setting was made, which PowerShell's registry provider does not tell.
        static let bugcheckArmed = "C:\\Users\\Public\\osmates-crash-on-ctrl-scroll.txt"

        // Right Control held and Scroll Lock pressed twice bugcheck Windows from the next boot on.
        func armsTheKeyboardBugcheck(_ name: String, in environment: IntegrationEnvironment) throws {
            try environment.run(
                environment.cli, "vm", "exec", name, "--", "reg.exe", "add", Self.bugcheckSetting, "/v",
                "CrashOnCtrlScroll", "/t", "REG_DWORD", "/d", "1", "/f")
            _ = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "[IO.File]::WriteAllText('\(Self.bugcheckArmed)', [DateTime]::UtcNow.ToFileTimeUtc().ToString())")
        }

        // Set, and before Windows started.
        func isArmed(_ name: String, in environment: IntegrationEnvironment) throws -> Bool {
            let state = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "$v = (Get-ItemProperty 'HKLM:\\SYSTEM\\CurrentControlSet\\Services\\kbdhid\\Parameters' "
                    + "-ErrorAction SilentlyContinue).CrashOnCtrlScroll; "
                    + "$t = Get-Content '\(Self.bugcheckArmed)' -ErrorAction SilentlyContinue; "
                    + "$b = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToFileTimeUtc(); \"$v $t $b\"")
            let fields = state.split(separator: " ")
            guard fields.count == 3, fields[0] == "1", let armed = Int64(fields[1]), let boot = Int64(fields[2]) else {
                return false
            }
            return armed < boot
        }

        // Without its agent, a Windows whose display is on shuts down at the press of the power button. The
        // restart loads the keyboard's bugcheck, which keyboard-bugcheck needs.
        func pressesThePowerButton(_ run: WindowsRun) async throws {
            let (environment, name, spec) = (run.environment, run.name, try run.spec)
            try armsTheKeyboardBugcheck(name, in: environment)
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
            let stopped = try await environment.eventually(timeout: .seconds(28)) {
                try environment.status(of: spec)?.state == .stopped
            }
            #expect(stopped, "the guest did not shut down at the press in 28 s")
            if !stopped {
                try await run.waitUntilStopped()
            }
            #expect(try environment.event("stopping: Pressing the power button.", of: name, after: agentStops) != nil)
            try await run.startsAlone(name, "--wait", "agent")
            #expect(try powerLog(PowerLog.crashes, of: name, in: environment) == crashesBefore, "a power cut")
            let pressed = try powerLog(PowerLog.shutdowns(1), of: name, in: environment)
            #expect(pressed.lowercased().contains("winlogon.exe"), "\(pressed)")
        }

        // ADR-0079: a running machine's snapshot keeps the desktop's screen; Undo Agent Session saves the machine
        // first, so that a revert to that snapshot brings the agent's work back (ADR-0077 point 10); processors and
        // memory changed while the machine is stopped reach Windows.
        func changesHardwareAndUndoesASession(_ run: WindowsRun) async throws {
            let (environment, name) = (run.environment, run.name)
            let clock = ContinuousClock()
            func snapshots() throws -> [SnapshotRecord] {
                try run.decoder.decode(
                    [SnapshotDetails].self,
                    from: Data(environment.run(environment.cli, "snapshot", "list", name, "--json").utf8)
                ).map(\.record)
            }
            let before = Set(try snapshots().map(\.id))
            defer {
                for snapshot in (try? snapshots()) ?? [] where !before.contains(snapshot.id) {
                    _ = try? environment.run(environment.cli, "snapshot", "delete", name, snapshot.id.uuidString)
                }
            }
            let screenName = "screen-\(run.id)"
            try environment.run(environment.cli, "snapshot", "create", name, "--name", screenName)
            let screen = try #require(try snapshots().first { $0.name == screenName })
            let png = try Data(contentsOf: try run.bundle.snapshot(screen.id).screen)
            #expect(png.count > 20_000, "a desktop's screen in \(png.count) bytes")

            let file = "agent-session-\(run.id).txt"
            func hasFile() throws -> Bool {
                try environment.run(
                    environment.cli, "vm", "exec", name, "--", "cmd.exe", "/c", "dir /b C:\\Users\\Public"
                ).contains(file)
            }
            let shown = environment.workDirectory.appending(path: "\(name)-session-screen.png")
            defer { try? FileManager.default.removeItem(at: shown) }
            var started = clock.now
            try environment.run(environment.cli, "vm", "screenshot", name, "--output", shown.path)
            let screenshot = clock.now - started
            let agent = try MCPSession(environment: environment, machine: name)
            let write: [String: Any] = [
                "vm": name, "argv": ["cmd.exe", "/c", "echo agent>C:\\Users\\Public\\\(file)"], "wait_seconds": 30,
            ]
            // The first change waits for the session snapshot and its full-size screen; the second takes none.
            started = clock.now
            let made = try agent.call("vm_exec", write)
            let first = clock.now - started
            #expect(made["isError"] as? Bool != true, "\(MCPSession.text(of: made))")
            started = clock.now
            let again = try agent.call("vm_exec", write)
            let second = clock.now - started
            #expect(again["isError"] as? Bool != true, "\(MCPSession.text(of: again))")
            agent.close()
            #expect(try snapshots().filter { $0.session != nil && !before.contains($0.id) }.count == 1)
            print(
                "An agent's first vm_exec took \(first) with the session snapshot, the second \(second); "
                    + "a full-size vm screenshot took \(screenshot).")
            try await run.keepsOneGuest(starting: name)
            let undone = clock.now
            try environment.run(environment.cli, "vm", "undo-session", name, "--yes")
            #expect(
                try await environment.eventually(timeout: .seconds(300)) { try !hasFile() }, "the undone session's file"
            )
            print("Undo Agent Session took \(clock.now - undone) to the agent's answer.")
            let saved = try #require(
                try snapshots().last {
                    if case .beforeRevert(_, let undoing) = $0.origin { undoing != nil } else { false }
                })
            try await run.keepsOneGuest(starting: name)
            try environment.run(environment.cli, "snapshot", "revert", name, saved.id.uuidString)
            #expect(
                try await environment.eventually(timeout: .seconds(300)) { try hasFile() }, "the saved session's file")

            let configuration = try MachineConfiguration.decode(Data(contentsOf: try run.bundle.configuration))
            let cpus = configuration.cpuCount > 2 ? configuration.cpuCount - 1 : configuration.cpuCount + 1
            let memory = configuration.memorySize == 6 << 30 ? 5 : 6
            try await environment.stopsAndWaits(name)
            try environment.run(
                environment.cli, "vm", "set", name, "--cpus", String(cpus), "--memory", "\(memory)G")
            try await run.keepsOneGuest(starting: name)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            #expect(
                try powerLog(
                    "(Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors", of: name, in: environment)
                    == String(cpus))
            let total = UInt64(
                try powerLog("(Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory", of: name, in: environment))
            #expect(total.map { $0 > UInt64(memory - 1) << 30 && $0 <= UInt64(memory) << 30 } == true, "\(total ?? 0)")
            try await environment.stopsAndWaits(name)
            try environment.run(
                environment.cli, "vm", "set", name, "--cpus", String(configuration.cpuCount), "--memory",
                "\(configuration.memorySize >> 20)M")
            try await run.keepsOneGuest(starting: name)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        }

        // The account at the screen, an administrator whose token UAC limits, asks through the agent's pipe,
        // finding osmates-agent on the machine's Path. Its Administrators and label rows answer the probe
        // windows-unelevated-admin-token (ADR-0131).
        func takesTheGuestsRequests(_ run: WindowsRun) async throws {
            let (environment, name) = (run.environment, run.name)
            let groups = try environment.guestOutput(
                name, options: ["--desktop"], "whoami.exe", "/groups", "/fo", "csv")
            let rows = groups.split(separator: "\n").filter {
                $0.contains("BUILTIN\\Administrators") || $0.contains("Mandatory Label")
            }
            print("Windows: guest-requests: the desktop's token has \(rows.joined(separator: " | ")).")
            let path = try environment.guestOutput(
                name, "reg.exe", "query", "HKLM\\SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Environment",
                "/v", "Path")
            #expect(path.contains("C:\\Program Files\\OSMates"), "\(path)")
            // A new worker can overlap the previous one during revert and restart.
            try await run.keepsOneGuest(starting: name)
            let marker = "C:\\Users\\Public\\guest-requests-marker.txt"
            try await GuestRequestChecks(
                environment: environment, name: name,
                host: { (["cmd.exe", "/c", "osmates-agent host \($0)"], ["--desktop"]) },
                mark: ["cmd.exe", "/c", "echo here>\(marker)"],
                marked: ["cmd.exe", "/c", "if exist \(marker) (echo present) else (echo absent)"],
                boot: [
                    "powershell.exe", "-NoProfile", "-Command",
                    "(Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('o')",
                ],
                bootTimeout: .seconds(900),
                // A disk's revert and a restart boot Windows to its login screen, and --desktop needs a session.
                afterBoot: { try await run.showsTheDesktop() }
            ).checks(snapshot: "guest-requests")
        }

        // A snapshot of the running machine's disk, which the agent flushes Windows' cache for first; returning to it
        // boots the disk as it was, without the file written or the zone set after it, and puts its clock back
        // (ADR-0065). The flush leaves the shares' drive alone, whose service a flush of its volume would end
        // (ADR-0043). The snapshot goes through the trash once the checks are done (ADR-0053): kept, it would hold the
        // old blocks of a kept clone's next compaction.
        func revertsASnapshot(_ run: WindowsRun) async throws {
            let (environment, name) = (run.environment, run.name)
            let before = "C:\\Users\\Public\\before-snapshot.txt"
            let after = "C:\\Users\\Public\\after-snapshot.txt"
            _ = try? environment.exec(name, ["cmd.exe", "/c", "del /q \(after)"])
            try environment.run(environment.cli, "vm", "exec", name, "--", "cmd.exe", "/c", "echo \(run.id)>\(before)")
            let identity = try hardware(of: name, in: environment)
            let license = try licensing(of: name, in: environment)
            let protection = try encryption(of: name, in: environment).protection
            let display = try MachineConfiguration.decode(Data(contentsOf: try run.bundle.configuration)).display
            let sharesService = "(Get-CimInstance Win32_Service -Filter \"Name='VirtioFsSvc'\").ProcessId"
            let serving = try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", sharesService)
            let load = try await startsADiskLoad(in: name, environment)
            var mark = try marksTheSource(name, in: environment)
            let copied = "copied-\(run.id)"
            let snapshot = try environment.run(environment.cli, "snapshot", "create", name, "--name", copied)
            #expect(!snapshot.contains("power cut"), "\(snapshot)")
            // The snapshot holds the clock as the bundle keeps it, but for the second the bundle's file waits.
            let listed = try run.decoder.decode(
                [SnapshotDetails].self,
                from: Data(environment.run(environment.cli, "snapshot", "list", name, "--json").utf8)
            ).map(\.record)
            let files = try run.bundle.snapshot(try #require(listed.first { $0.name == copied }).id)
            let held = try Self.clock(at: files.realTimeClock)
            let kept = try Self.clock(at: try run.bundle.realTimeClock)
            #expect(abs(held - kept) <= 2, "the snapshot's clock \(held), the bundle's \(kept)")
            // Another zone after the snapshot moves the bundle's clock, and the revert puts the snapshot's back.
            let (zone, moved): (String, Int64) =
                abs(held - 25200) > 2 ? ("SE Asia Standard Time", 25200) : ("Tokyo Standard Time", 32400)
            _ = try powerLog("tzutil.exe /s \"\(zone)\"", of: name, in: environment)
            let bundle = try run.bundle
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    (try? Self.clock(at: bundle.realTimeClock)) == moved
                }, "the bundle's clock in \(zone)")
            #expect(
                try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", sharesService)
                    == serving && serving != "0", "\(serving)")
            try await checksTheSource(name, since: mark, loaded: true, after: "a snapshot", in: environment)
            try stopsTheDiskLoad(load, in: name, environment)
            try environment.run(environment.cli, "vm", "exec", name, "--", "cmd.exe", "/c", "echo after>\(after)")
            // A revert creates a new worker, so check that the previous guest has stopped.
            try await run.keepsOneGuest(starting: name)
            try environment.run(environment.cli, "snapshot", "revert", name, copied)
            // Read before the reverted Windows answers, whose zone the worker loads again.
            let reverted = try Self.clock(at: bundle.realTimeClock)
            #expect(
                abs(reverted - held) <= 2, "after the revert \(reverted), the snapshot's \(held), \(zone)'s \(moved)")
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    let listing = try environment.run(
                        environment.cli, "vm", "exec", name, "--", "cmd.exe", "/c", "dir /b C:\\Users\\Public")
                    return listing.contains("before-snapshot.txt") && !listing.contains("after-snapshot.txt")
                }, "the reverted disk")
            #expect(try environment.guestOutput(name, "cmd.exe", "/c", "type \(before)") == run.id)
            let revertedZone = try guestZone(of: name, in: environment)
            #expect(abs(revertedZone.offset - held) <= 2, "\(revertedZone), the zone the snapshot kept")
            // The reverted disk's boot is the first write to it after a clone.
            mark = try marksTheSource(name, bootedFrom: mark, in: environment)
            try await checksTheSource(name, since: mark, loaded: false, after: "a revert", in: environment)
            #expect(try hardware(of: name, in: environment) == identity, "after a revert")
            // Windows' license row and client machine ID are the snapshot's (ADR-0114).
            #expect(try licensing(of: name, in: environment) == license, "the license row after a revert")
            // BitLocker unlocked the reverted drive by itself, with its TPM state reverted beside it.
            #expect(try encryption(of: name, in: environment).protection == protection)
            // ADR-0044: the machine starts with the display it had last, which Windows shows at the latest once
            // someone signs in; the login screen may show a mode Windows' display database keeps.
            let restarted = try MachineConfiguration.decode(Data(contentsOf: try run.bundle.configuration))
            #expect(restarted.display == display)
            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    try environment.run(environment.cli, "vm", "info", name).contains("Screen: the login screen shows")
                }, "the login screen after a restart")
            try await run.showsTheDesktop()
            let size = try #require(display.map { "\($0.width) x \($0.height)" })
            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    try shownSize(of: name, in: environment) == size
                }, "the size after a restart")
            try environment.run(environment.cli, "snapshot", "delete", name, copied)
            try await environment.emptiesTheTrash(after: "deleting \(copied)")
        }

        // ADR-0064: what Windows reads of its VM Generation ID through vmgencounter.sys, IOCTL_VMGENCOUNTER_READ: 16
        // bytes, as hex. Read() polls, with no input. Wait(path) writes "waiting" and the value to the file, then
        // passes that value in, which leaves the request waiting until the generation differs, and writes both.
        static let generationCounterType = """
            Add-Type -TypeDefinition 'using System; using System.IO; using System.Runtime.InteropServices; \
            using Microsoft.Win32.SafeHandles; public static class VmGeneration { \
            [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern SafeFileHandle \
            CreateFile(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, \
            IntPtr template); \
            [DllImport("kernel32.dll", SetLastError = true)] static extern bool DeviceIoControl(SafeFileHandle device, \
            uint code, byte[] input, uint inputLength, byte[] output, uint outputLength, out uint returned, \
            IntPtr overlapped); \
            static string Control(SafeFileHandle device, byte[] input, out byte[] value) { \
            value = new byte[16]; uint returned; \
            if (!DeviceIoControl(device, 0x32C004, input, input == null ? 0u : 16u, value, 16, out returned, \
            IntPtr.Zero)) { return "read " + Marshal.GetLastWin32Error(); } \
            return BitConverter.ToString(value, 0, (int)returned); } \
            static SafeFileHandle Open() { \
            return CreateFile(@"\\\\.\\VmGenerationCounter", 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero); } \
            public static string Read() { using (var device = Open()) { \
            if (device.IsInvalid) { return "open " + Marshal.GetLastWin32Error(); } \
            byte[] value; return Control(device, null, out value); } } \
            public static void Wait(string path) { using (var device = Open()) { \
            if (device.IsInvalid) { File.WriteAllText(path, "open " + Marshal.GetLastWin32Error()); return; } \
            byte[] current; byte[] next; var before = Control(device, null, out current); \
            File.WriteAllText(path, "waiting " + before); \
            File.WriteAllText(path, before + " " + Control(device, current, out next)); } } }'
            """

        static let generationCounter = generationCounterType + "\n[VmGeneration]::Read()"
        static let generationWait = "C:\\Users\\Public\\osmates-generation-wait.txt"
        static let generationWaiter = generationCounterType + "\n[VmGeneration]::Wait('\(generationWait)')"

        func generation(of name: String, in environment: IntegrationEnvironment) throws -> String {
            try powerLog(Self.generationCounter, of: name, in: environment)
        }

        // Where the keyboard's keys go on the user's desktop: the foreground window's process, title and class, the
        // modifiers Windows holds down, Caps Lock, and how long ago Windows took its last input. A foreground window of
        // 0 means that another desktop takes the input, as a secure desktop does.
        static let keyboardFocus = """
            Add-Type -TypeDefinition 'using System; using System.Text; using System.Runtime.InteropServices; \
            public static class KeyboardFocus { public struct LastInput { public uint Size; public uint Time; } \
            [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow(); \
            [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr w, out uint p); \
            [DllImport("user32.dll", CharSet = CharSet.Unicode)] \
            public static extern int GetWindowText(IntPtr w, StringBuilder s, int n); \
            [DllImport("user32.dll", CharSet = CharSet.Unicode)] \
            public static extern int GetClassName(IntPtr w, StringBuilder s, int n); \
            [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int key); \
            [DllImport("user32.dll")] public static extern bool GetLastInputInfo(ref LastInput i); }'
            $w = [KeyboardFocus]::GetForegroundWindow(); $p = [uint32]0
            [void][KeyboardFocus]::GetWindowThreadProcessId($w, [ref]$p)
            $t = New-Object Text.StringBuilder 256; [void][KeyboardFocus]::GetWindowText($w, $t, 256)
            $c = New-Object Text.StringBuilder 256; [void][KeyboardFocus]::GetClassName($w, $c, 256)
            $held = @(@{Shift=0x10; Ctrl=0x11; Alt=0x12; LWin=0x5B; RWin=0x5C}.GetEnumerator() | \
            ? { [KeyboardFocus]::GetAsyncKeyState($_.Value) -band 0x8000 } | % { $_.Key })
            $i = New-Object KeyboardFocus+LastInput; $i.Size = 8; [void][KeyboardFocus]::GetLastInputInfo([ref]$i)
            $age = (([Environment]::TickCount -band 0xFFFFFFFFL) - $i.Time + 0x100000000L) % 0x100000000L
            "foreground $w $((Get-Process -Id $p -ErrorAction SilentlyContinue).ProcessName) '$t' ($c), " + \
            "held [$($held -join ' ')], Caps Lock $([Console]::CapsLock), last input $age ms ago"
            """

        // Keys that missed Notepad after a revert: the screen, Notepad's document in any window and the focused
        // window, the keyboard's focus, the screen's state, the machine's events after `mark`, and the worker's lines
        // since `date`, which say how the USB ports came back. The keyboard's focus goes last, as it starts a program
        // on the desktop.
        func recordsWhereTheKeysWent(
            _ name: String, after mark: UInt64, since date: Date, in environment: IntegrationEnvironment
        ) -> String {
            func read(_ body: () throws -> String) -> String {
                do { return try body() } catch { return "unread: \(error)" }
            }
            let screenshot = environment.workDirectory.appending(path: "\(name)-keys-after-revert.png")
            if (try? environment.run(environment.cli, "vm", "screenshot", name, "--output", screenshot.path)) != nil,
                let image = try? Data(contentsOf: screenshot)
            {
                Attachment.record(image, named: screenshot.lastPathComponent)
            }
            try? FileManager.default.removeItem(at: screenshot)
            let notepad = read {
                let tree = try environment.elements(of: name, ["--scope", "screen", "--elements", "2000"]).tree
                guard let document = tree.window(of: "Notepad.exe")?.first(where: { $0.role == .document })
                else { return "no Notepad document on the screen" }
                return "Notepad's document holds \(document.value?.count ?? 0) characters, states "
                    + document.states.map(\.rawValue).joined(separator: " ")
            }
            let focused = read {
                let tree = try environment.elements(of: name).tree
                let root = tree.elements.first { $0.depth == 0 }
                return "the focused window is \(root?.app ?? "no app")'s \"\(root?.name ?? "")\" of "
                    + "\(tree.elements.count) elements"
            }
            let info = read { try environment.run(environment.cli, "vm", "info", name) }
            Attachment.record(info, named: "\(name)-info-after-revert.txt")
            let events = read { try environment.events(of: name, after: mark).joined(separator: "\n") }
            Attachment.record(events, named: "\(name)-events-after-revert.txt")
            let worker = read { try environment.workerLog(of: name, since: date).joined(separator: "\n") }
            Attachment.record(worker, named: "\(name)-worker-after-revert.txt")
            let keyboard = read {
                try environment.guestOutput(
                    name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command", Self.keyboardFocus)
            }
            let screen = info.split(separator: "\n").filter { $0.contains("Screen") }.joined(separator: "; ")
            let ports = worker.split(separator: "\n").filter { $0.contains("xHCI") || $0.contains("USB") }
            let summary =
                "\(notepad); \(focused); the desktop: \(keyboard); \(screen.isEmpty ? "no screen line" : screen); "
                + "events: \(events.split(separator: "\n").joined(separator: " | ")); the worker's USB lines: "
                + "\(ports.isEmpty ? "none" : ports.joined(separator: " | "))"
            print("Keys after the revert: \(summary)")
            return summary
        }

        // ADR-0064: a snapshot with memory of the running machine and its revert, each timed. The guest goes on from
        // the saved state: its uptime from the saved one, a file written after the snapshot gone, the clock set again
        // by the agent, the network back with an address after the link's bounce, the display and the TPM as they
        // were, and the keyboard typing into the Notepad that was open, as before the save; keys that miss it record
        // where they went. Windows reads a new VM Generation ID, and a read that waited for it since before the
        // snapshot returns it. The snapshot, as large as the machine's memory, goes on every path.
        func revertsASnapshotWithMemory(_ run: WindowsRun) async throws {
            let (environment, name) = (run.environment, run.name)
            let marker = "C:\\Users\\Public\\after-memory-snapshot.txt"
            _ = try? environment.exec(name, ["cmd.exe", "/c", "del /q \(marker)"])
            defer { _ = try? environment.exec(name, ["taskkill.exe", "/f", "/im", "Notepad.exe"]) }
            try await opensNotepad(on: name, in: environment)
            let before = try generation(of: name, in: environment)
            #expect(before.count == 47, "the generation counter's 16 bytes: \(before)")
            let waiter = try startsAProcess(
                Self.generationWaiter,
                preparing: "Remove-Item -Force \(Self.generationWait) -ErrorAction SilentlyContinue; ", in: name,
                environment)
            defer { _ = try? environment.exec(name, ["taskkill.exe", "/f", "/pid", waiter]) }
            func waited() throws -> String {
                try powerLog(
                    "Get-Content -Raw \(Self.generationWait) -ErrorAction SilentlyContinue", of: name, in: environment)
            }
            var waiting = ""
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    waiting = try waited()
                    return waiting == "waiting \(before)"
                }, "the waiting read: \(waiting)")
            // The keyboard reaches Notepad before the save, so that a miss after the revert is the revert's.
            let control = SeededText.printable(count: 100, seed: 6400)
            let typedBefore = try await typedInNotepad(control, on: name, in: environment).text
            #expect(typedBefore == control, "typed before the snapshot: \(Self.firstDifference(typedBefore, control))")
            let size = try shownSize(of: name, in: environment)
            let tpmReady = try powerLog("(Get-Tpm).TpmReady", of: name, in: environment)
            // The processor its saved guest saw comes back with it (ADR-0096).
            let identity = try hardware(of: name, in: environment)
            let processor = try environment.info(of: name).configuration?.processor
            let snapshotName = "memory-\(run.id)"
            let clock = ContinuousClock()
            // Windows PowerShell's .NET has no TickCount64; TickCount's 32 bits hold 24 days of uptime.
            let uptime = try #require(Int64(powerLog("[Environment]::TickCount", of: name, in: environment)))
            let saving = clock.now
            let created = try environment.run(
                environment.cli, "snapshot", "create", name, "--name", snapshotName, "--memory")
            let saved = clock.now - saving
            var isDeleted = false
            defer {
                if !isDeleted { _ = try? environment.run(environment.cli, "snapshot", "delete", name, snapshotName) }
            }
            #expect(created.contains("memory"), "\(created)")
            try environment.run(environment.cli, "vm", "exec", name, "--", "cmd.exe", "/c", "echo after>\(marker)")
            // The revert starts the machine again; checked before its timing and event mark.
            try await run.keepsOneGuest(starting: name)
            let (mark, revertedAt) = (try environment.lastEvent(of: name), Date.now)
            let reverting = clock.now
            try environment.run(environment.cli, "snapshot", "revert", name, snapshotName)
            let reverted = clock.now - reverting
            var answered = Duration.zero
            #expect(
                try await environment.eventually(timeout: .seconds(120)) {
                    let listing = try environment.guestOutput(name, "cmd.exe", "/c", "dir /b C:\\Users\\Public")
                    answered = clock.now - reverting
                    return !listing.contains("after-memory-snapshot.txt")
                }, "the restored guest's disk and memory")
            print(
                "The snapshot with memory took \(saved), the revert \(reverted), the agent answered \(answered) after it."
            )
            let resumed = try #require(Int64(powerLog("[Environment]::TickCount", of: name, in: environment)))
            // The guest's counter stood still from the save to the restore.
            let since = Int64((clock.now - reverting) / .milliseconds(1))
            #expect(resumed >= uptime && resumed - uptime < since + 30_000, "uptime \(uptime) ms, then \(resumed) ms")
            let after = try generation(of: name, in: environment)
            #expect(after.count == 47 && after != before, "the VM generation \(before), then \(after)")
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    waiting = try waited()
                    return waiting == "\(before) \(after)"
                }, "the read that waited from before the snapshot: \(waiting)")
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    let utc = try powerLog(
                        "[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()", of: name, in: environment)
                    return abs((Int64(utc) ?? 0) - Int64(Date.now.timeIntervalSince1970 * 1000)) < 2000
                }, "the guest's clock set again")
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    let address = try powerLog(
                        "(Get-NetIPAddress -AddressFamily IPv4 -InterfaceAlias Ethernet* -ErrorAction Stop).IPAddress",
                        of: name, in: environment)
                    return !address.isEmpty && !address.hasPrefix("169.254.")
                }, "the network after the link's bounce")
            #expect(try powerLog("(Get-Tpm).TpmReady", of: name, in: environment) == tpmReady)
            #expect(try shownSize(of: name, in: environment) == size)
            #expect(try hardware(of: name, in: environment) == identity, "after the revert to memory")
            #expect(try environment.info(of: name).configuration?.processor == processor)
            let text = SeededText.printable(count: 100, seed: 6401)
            do {
                let (typed, focus) = try await typedInNotepad(text, on: name, in: environment)
                if typed != text {
                    let difference = Self.firstDifference(typed, text)
                    let went = recordsWhereTheKeysWent(name, after: mark, since: revertedAt, in: environment)
                    Issue.record("typed after the revert: \(difference); the focus action: \(focus); \(went)")
                }
            } catch {
                let went = recordsWhereTheKeysWent(name, after: mark, since: revertedAt, in: environment)
                Issue.record("typing after the revert: \(error); \(went)")
            }
            try environment.run(environment.cli, "snapshot", "delete", name, snapshotName)
            isDeleted = true
            try await environment.emptiesTheTrash(after: "deleting \(snapshotName)")
        }

        // A clone is another machine to Windows. It is taken and deleted while the source writes;
        // disk-clone-boot boots a copy while the source writes. It keeps the source's processor,
        // whose name the person changes only while a machine is shut down (ADR-0096).
        func clonesWhileItWrites(_ run: WindowsRun) async throws {
            let (environment, name) = (run.environment, run.name)
            let source = try hardware(of: name, in: environment)
            let license = try licensing(of: name, in: environment)
            // A Windows clone's result says it needs a license of its own (ADR-0114).
            let said = try environment.run(environment.cli, "vm", "clone", name, "\(name)-license")
            environment.delete("\(name)-license")
            #expect(said.contains("Windows sees the clone as another PC, which needs a license of its own."), "\(said)")
            let sourceFile = try run.bundle.configuration
            let recorded = try Data(contentsOf: sourceFile)
            let refusal = environment.failure(["vm", "set", name, "--processor-name", "X"])
            let stopped =
                "\(name)'s processors, memory, processor name, network, Rosetta, 3D acceleration and Secure Boot "
                + "change only while it is shut down."
            #expect(
                refusal?.contains(stopped) == true
                    && refusal?.contains("To shut down \(name): osmates vm stop \(name)") == true,
                "\(refusal ?? "changed")")
            #expect(try Data(contentsOf: sourceFile) == recorded, "config.json as it was")
            var load = try await startsADiskLoad(in: name, environment)
            var mark = try marksTheSource(name, in: environment)
            let clone = try run.decoder.decode(
                MachineDetails.self,
                from: Data(try environment.run(environment.cli, "vm", "clone", name, "\(name)-clone", "--json").utf8))
            defer { environment.remove(clone.name) }
            try await checksTheSource(name, since: mark, loaded: true, after: "vm clone", in: environment)
            try stopsTheDiskLoad(load, in: name, environment)
            let processor = try #require(try run.configuration().processor)
            #expect(clone.processor == processor, "the source's processor")
            let renamed = try environment.run(
                environment.cli, "vm", "set", clone.name, "--processor-name", "OSMates Test CPU")
            #expect(
                renamed.contains(
                    "Processor: OSMates Test CPU by \(processor.manufacturer), \(processor.clockSpeed) MHz, ID "
                        + String(format: "%08X", processor.midr) + "."), "\(renamed)")
            let empty = environment.failure(["vm", "set", clone.name, "--processor-name", ""])
            #expect(
                empty?.contains(ProcessorModelError.invalidName("").description) == true
                    && empty?.contains("specification is invalid") == false, "\(empty ?? "renamed")")
            try await run.stops()
            try await run.startsAlone(clone.name, "--wait", "agent")
            // Windows may restart the agent while it takes in the clone's new devices.
            var cloned: Hardware?
            _ = try await environment.eventually(timeout: .seconds(120)) {
                cloned = try? hardware(of: clone.name, in: environment)
                return cloned != nil
            }
            #expect(cloned?.uuid == clone.id.description && cloned?.biosSerialNumber == clone.id.smbiosSerialNumber)
            #expect(cloned?.uuid != source.uuid && cloned?.biosSerialNumber != source.biosSerialNumber)
            #expect(cloned?.processor == "OSMates Test CPU", "\(String(describing: cloned))")
            #expect(cloned?.processorNameStrings.allSatisfy { $0 == "OSMates Test CPU" } == true)
            #expect(
                [cloned?.processorManufacturer, cloned?.processorID] == [
                    source.processorManufacturer, source.processorID,
                ])
            #expect(cloned?.maxClockSpeeds == source.maxClockSpeeds && cloned?.midrs == source.midrs)
            // What day 0 read of a clone: its LicenseStatus, and its source's KMS client machine ID (ADR-0114).
            let clonedLicense = try licensing(of: clone.name, in: environment)
            #expect(clonedLicense.licenseStatus == Self.cloneLicenseStatus, "\(clonedLicense)")
            #expect(
                clonedLicense.clientMachineID == license.clientMachineID, "\(clonedLicense), the source's \(license)")
            try await environment.stopsAndWaits(clone.name)
            try await run.answers()
            load = try await startsADiskLoad(in: name, environment)
            mark = try marksTheSource(name, in: environment)
            environment.delete(clone.name)
            #expect(try environment.virtualMachines().allSatisfy { $0.name != clone.name }, "the clone was not deleted")
            try await checksTheSource(name, since: mark, loaded: true, after: "the clone's deletion", in: environment)
            try stopsTheDiskLoad(load, in: name, environment)
        }

        // Windows Error Reporting logs a bugcheck, 0xE2 for one from the keyboard, at the next boot.
        static let keyboardBugchecks = """
            @(Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-WER-SystemErrorReporting';\
            Id=1001} -ErrorAction SilentlyContinue | ? { $_.Properties[0].Value -like '0x000000e2*' }).Count
            """

        // The boot Windows runs and its clock, as FILETIMEs.
        static let bootAndNow = """
            "$((Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToFileTimeUtc()) \
            $([DateTime]::UtcNow.ToFileTimeUtc())"
            """

        // Kernel-Power 41 since a FILETIME, logged at the start after a stop that was not a shutdown: when, and its
        // BugcheckCode in decimal, 226 for 0xE2.
        static func uncleanStarts(since time: Int64) -> String {
            "Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-Kernel-Power';Id=41;"
                + "StartTime=[DateTime]::FromFileTimeUtc(\(time))} -ErrorAction SilentlyContinue | % { "
                + "$d = ([xml]$_.ToXml()).Event.EventData.Data; "
                + "\"$($_.TimeCreated.ToFileTimeUtc()) $(($d | ? Name -eq 'BugcheckCode').'#text')\" }"
        }

        // What Windows says of the crash dump: volmgr's events since a FILETIME with their text, and MEMORY.DMP.
        static func dumpEvents(since time: Int64) -> String {
            "Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='volmgr';"
                + "StartTime=[DateTime]::FromFileTimeUtc(\(time))} -ErrorAction SilentlyContinue | % { "
                + "\"volmgr $($_.Id) $($_.TimeCreated.ToString('o')): $($_.Message -replace '\\s+', ' ')\" }; "
                + "Get-Item C:\\Windows\\MEMORY.DMP -ErrorAction SilentlyContinue | % { "
                + "\"MEMORY.DMP $($_.LastWriteTimeUtc.ToString('o')) $($_.Length)\" }"
        }

        // A bugcheck from the keyboard leaves vCPUs inside the interrupts that stopped them, and the machine
        // restarts; each vCPU starts with its GIC CPU interface as at power-on, and Windows boots again.
        // Judged by that boot and its Kernel-Power 41: a bugcheck soon after a boot can take the last run's WER 1001
        // out of the System log, so a count of them need not grow (ADR-0059).
        func bugchecksFromTheKeyboard(_ run: WindowsRun) async throws {
            let (environment, name) = (run.environment, run.name)
            if !(try isArmed(name, in: environment)) {
                try armsTheKeyboardBugcheck(name, in: environment)
                _ = try? environment.exec(name, ["shutdown.exe", "/r", "/t", "0"])
                #expect(
                    try await environment.eventually(timeout: .seconds(300)) {
                        try isArmed(name, in: environment)
                    }, "Windows did not start again with the keyboard's bugcheck")
                run.note("it set CrashOnCtrlScroll and restarted Windows first")
            }
            let clocks = try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", Self.bootAndNow)
                .split(separator: " ").compactMap { Int64($0) }
            try #require(clocks.count == 2, "\(clocks)")
            let keys = clocks[1]
            let reports = try powerLog(Self.keyboardBugchecks, of: name, in: environment)
            let crashed = try environment.lastEvent(of: name)
            let pressed = Date.now
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }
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

            // A boot that started after the keys; WMI's boot time of the same boot can move with the guest's clock.
            var answer = ""
            var restarted = false
            _ = try await environment.eventually(timeout: .seconds(300)) {
                do {
                    let current = try environment.guestOutput(
                        name, "powershell.exe", "-NoProfile", "-Command", Self.bootAndNow)
                    answer = "boot \(current)"
                    restarted = current.split(separator: " ").first.flatMap { Int64($0) }.map { $0 > keys } == true
                } catch {
                    answer = "\(error)"
                }
                return restarted
            }
            var starts = ""
            var logged = false
            if restarted {
                // A stop screen draws on the firmware framebuffer while the agent is silent: no fall back (ADR-0114).
                try noFallBack(of: name, after: crashed, in: environment, "a keyboard bugcheck")
                logged = try await environment.eventually(timeout: .seconds(60)) {
                    starts = try powerLog(Self.uncleanStarts(since: keys), of: name, in: environment)
                    return starts.split(whereSeparator: \.isNewline).contains { $0.hasSuffix(" 226") }
                }
                let after = (try? powerLog(Self.keyboardBugchecks, of: name, in: environment)) ?? "unread"
                run.note("WER 1001 0xE2: \(reports) before the keys, \(after) after")
            }
            guard !logged else { return }
            let dump =
                (try? environment.workerLog(of: name, since: pressed).filter {
                    $0.contains("Set Features 07h") || $0.contains(" of 32 ")
                }) ?? []
            let events = (try? powerLog(Self.dumpEvents(since: keys), of: name, in: environment)) ?? "unread"
            let detail =
                "Kernel-Power 41 since the keys: \(starts.isEmpty ? "none" : starts); \(events); the dump writer in the "
                + "worker's log: \(dump.isEmpty ? "none" : dump.joined(separator: " | "))"
            let failure =
                restarted
                ? "Windows started again without Kernel-Power 41 for the keyboard's bugcheck"
                : answer.hasPrefix("boot")
                    ? "Windows did not start again after the keys"
                    : "the guest agent did not answer after the restart: \(answer)"
            Issue.record("\(failure); \(detail)")
        }

        static let inputLog = WindowsInputRecorder.log
        static let inputRecorderPath = WindowsInputRecorder.path
        static let inputRecorder = WindowsInputRecorder.script

        // The recorder's window, maximized in the signed-in session; returns its job.
        func startInputRecorder(_ name: String, in environment: IntegrationEnvironment) async throws -> String {
            _ = try? environment.exec(name, ["cmd.exe", "/c", "del /q \(Self.inputLog)"])
            let script = environment.workDirectory.appending(path: "\(name)-input.ps1")
            try Data(Self.inputRecorder.utf8).write(to: script)
            defer { try? FileManager.default.removeItem(at: script) }
            try environment.run(environment.cli, "vm", "copy", script.path, "\(name):\(Self.inputRecorderPath)")
            let recorder = try detach(
                name, ["--desktop"],
                [
                    "powershell.exe", "-NoProfile", "-STA", "-ExecutionPolicy", "Bypass", "-File",
                    Self.inputRecorderPath,
                    "-Log", Self.inputLog,
                ], in: environment)
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try environment.guestOutput(
                        name, options: ["--desktop"], "powershell.exe", "-NoProfile", "-Command",
                        "@(Get-Process powershell | ? MainWindowTitle -eq '\(WindowsInputRecorder.title)').Count")
                        == "1"
                }, "the window that records input")
            return recorder
        }

        // ADR-0113: Windows sets the tablet's Resolution Multiplier, so `vm scroll` reaches applications in
        // parts of a WHEEL_DELTA, and each whole notch is one message of 120; the hooks see none injected. Both HID mice,
        // the tablet and the relative mouse, are working.
        func turnsTheWheelByParts(_ run: WindowsRun) async throws {
            let (environment, name) = (run.environment, run.name)
            let recorder = try await startInputRecorder(name, in: environment)
            defer { _ = try? environment.run(environment.cli, "job", "cancel", recorder) }
            let described = try environment.run(environment.cli, "vm", "info", name)
            let shown = try #require(described.firstMatch(of: /Display (\d+) x (\d+)/), "\(described)")
            let centre = [String(try #require(Int(shown.output.1)) / 2), String(try #require(Int(shown.output.2)) / 2)]
            for (arguments, expected) in [
                (["--dy", "0.25"], ["020A -30"]), (["--dx", "0.5"], ["020E 60"]), (["--dy", "1"], ["020A -120"]),
                (["--dy", "3"], ["020A -120", "020A -120", "020A -120"]),
            ] {
                let before = try recordedInput(in: name, environment).count
                try IntegrationEnvironment.run(environment.cli, ["vm", "scroll", name] + centre + arguments)
                var wheels: [RecordedInput.Wheel] = []
                _ = try await environment.eventually(timeout: .seconds(5)) {
                    wheels = try recordedInput(in: name, environment, after: before).compactMap(\.wheel)
                    return wheels.count >= expected.count
                }
                try await Task.sleep(for: .milliseconds(500))
                wheels = try recordedInput(in: name, environment, after: before).compactMap(\.wheel)
                #expect(wheels.map(\.message) == expected, "\(arguments): \(wheels)")
                let injected = wheels.filter(\.isInjected)
                #expect(injected.isEmpty, "\(arguments): \(wheels)")
            }
            let mice = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "Get-PnpDevice -Class Mouse -PresentOnly | % { \"$($_.Status)|$($_.InstanceId)\" }")
            for product in ["0002", "0006"] {
                #expect(
                    mice.split(whereSeparator: \.isNewline).contains {
                        $0.hasPrefix("OK|HID\\VID_1209&PID_\(product)")
                    },
                    "\(product): \(mice)")
            }
        }

        // The USB keyboard's and tablet's instance IDs, found by the names the devices give, and what Windows keeps of
        // their power: the Device Parameters values and DEVPKEY_Device_PowerData's most recent state and capabilities
        // (CM_POWER_DATA).
        static let inputDevices = """
            Get-PnpDevice -PresentOnly | ? { $_.InstanceId -like 'USB\\*' } | % { \
            $n = (Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName DEVPKEY_Device_BusReportedDeviceDesc \
            -ErrorAction SilentlyContinue).Data; \
            if ($n -in 'OSMates USB Keyboard', 'OSMates USB Tablet') { \
            $k = Get-ItemProperty "HKLM:\\SYSTEM\\CurrentControlSet\\Enum\\$($_.InstanceId)\\Device Parameters"; \
            $d = (Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName DEVPKEY_Device_PowerData).Data; \
            "$n|$($_.InstanceId)|SelectiveSuspendEnabled $($k.SelectiveSuspendEnabled) DeviceSelectiveSuspended \
            $($k.DeviceSelectiveSuspended) PD_MostRecentPowerState $([BitConverter]::ToUInt32($d, 4)) \
            PD_Capabilities 0x$([BitConverter]::ToUInt32($d, 8).ToString('x'))" } }
            """

        struct InputDevice {
            var name: String
            var instance: String
            var power: String
        }

        func inputDevices(of name: String, in environment: IntegrationEnvironment) throws -> [InputDevice] {
            try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", Self.inputDevices).split(
                whereSeparator: \.isNewline
            ).compactMap { line in
                let fields = line.split(separator: "|", maxSplits: 2).map(String.init)
                return fields.count == 3 ? InputDevice(name: fields[0], instance: fields[1], power: fields[2]) : nil
            }.sorted { $0.name < $1.name }
        }

        // HID selective suspend (Selective Suspend for HID Over USB Devices on Microsoft Learn), which Windows reads when
        // it starts the device.
        func setSelectiveSuspend(
            _ value: UInt8, of devices: [InputDevice], in name: String, _ environment: IntegrationEnvironment
        )
            throws
        {
            for device in devices {
                _ = try environment.guestOutput(
                    name, "powershell.exe", "-NoProfile", "-Command",
                    "Set-ItemProperty -Path 'HKLM:\\SYSTEM\\CurrentControlSet\\Enum\\\(device.instance)\\Device Parameters' "
                        + "-Name SelectiveSuspendEnabled -Type Binary -Value ([byte[]](\(value))); "
                        + "pnputil.exe /restart-device '\(device.instance)' | Out-Null")
            }
        }

        func recordedInput(in name: String, _ environment: IntegrationEnvironment) throws -> [String] {
            try environment.guestOutput(name, "cmd.exe", "/c", "type \(Self.inputLog)").split(
                whereSeparator: \.isNewline
            )
            .map { $0.trimmingCharacters(in: .whitespaces) }
        }

        func recordedInput(in name: String, _ environment: IntegrationEnvironment, after count: Int) throws
            -> [RecordedInput]
        {
            try recordedInput(in: name, environment).dropFirst(count).compactMap(RecordedInput.init)
        }

        // ADR-0059: keys and a move after 10 minutes without input reach the guest once, judged by the hooks (ADR-0074).
        func wakesTheKeyboardAndTablet(_ run: WindowsRun) async throws {
            let (environment, name) = (run.environment, run.name)
            let devices = try inputDevices(of: name, in: environment)
            try #require(devices.count == 2, "\(devices)")
            // Windows' default, which a run of the step that stopped part way can have left on.
            let changed = devices.filter { $0.power.firstMatch(of: /SelectiveSuspendEnabled (\S*)/)?.1 != "0" }
            if !changed.isEmpty {
                run.note("it set SelectiveSuspendEnabled 0 first: \(changed.map { "\($0.name) \($0.power)" })")
                try setSelectiveSuspend(0, of: changed, in: name, environment)
            }
            let recorder = try await startInputRecorder(name, in: environment)
            defer {
                _ = try? environment.run(environment.cli, "job", "cancel", recorder)
                try? setSelectiveSuspend(0, of: devices, in: name, environment)
            }
            let described = try environment.run(environment.cli, "vm", "info", name)
            let shown = try #require(described.firstMatch(of: /Display (\d+) x (\d+)/), "\(described)")
            let display = (width: try #require(Double(shown.output.1)), height: try #require(Double(shown.output.2)))
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }

            // Where the pointer stands before each input, where Windows can send the window moves of its own.
            var pointer = (x: 400, y: 300)
            func idles(for idle: Duration, phase: String) async throws {
                _ = try session.call(
                    "input_actions", ["vm": name, "actions": [["action": "left_click", "coordinate": [400, 300]]]])
                pointer = (400, 300)
                run.note("\(phase): no input from \(Date.now.formatted(.iso8601))")
                try await Task.sleep(for: idle)
            }

            // Returns when it sent the input.
            func typesAndMoves(_ text: String, keys: [String], to point: [Int], phase: String) async throws -> Date {
                let before = try recordedInput(in: name, environment).count
                let sent = (Date.now, ContinuousClock.now)
                let typed = try session.call(
                    "input_actions",
                    [
                        "vm": name,
                        "actions": [["action": "type", "text": text], ["action": "mouse_move", "coordinate": point]],
                    ])
                #expect(typed["isError"] as? Bool != true, "\(phase): \(typed)")
                var lines: [RecordedInput] = []
                var windowKeys: [String] {
                    lines.compactMap { if case .key(let name) = $0 { name } else { nil } }
                }
                _ = try await environment.eventually(timeout: .seconds(5)) {
                    lines = try recordedInput(in: name, environment, after: before)
                    return lines.compactMap(\.hookKey).count >= 2 * keys.count && lines.contains(where: \.isHookMove)
                        && windowKeys.count >= keys.count && lines.contains(where: \.isWindowMove)
                }
                let settledAfter = ContinuousClock.now - sent.1
                // So that a late repeat the hooks see fails too.
                try await Task.sleep(for: .seconds(1))
                lines = try recordedInput(in: name, environment, after: before)
                let hooked = lines.compactMap(\.hookLine)
                let counts = ["key", "move", "button"].map { kind in
                    "\(hooked.filter { $0.hasPrefix("hook \(kind) ") }.count) \(kind)"
                }
                let moves = lines.filter(\.isWindowMove)
                run.note(
                    "\(phase): \(lines.count) lines \(settledAfter) after the input; the hooks saw "
                        + (hooked.isEmpty ? "nothing" : "\(counts.joined(separator: ", ")): \(hooked)")
                        + "; the window got \(moves.count) moves: \(moves)")
                let faults = RecordedInput.faults(
                    in: lines, keys: keys, point: (point[0], point[1]), pointer: pointer, display: display)
                for fault in faults {
                    Issue.record("\(phase): \(fault): \(lines)")
                }
                pointer = (point[0], point[1])
                return sent.0
            }

            func linkLines(since date: Date) throws -> [String] {
                try environment.workerLog(of: name, since: date).filter { $0.contains("xHCI port") }.map(String.init)
            }

            // The port's last line says it is suspended, its device armed.
            func isSuspended(_ port: Int, in lines: [String]) -> Bool {
                lines.last { $0.contains("xHCI port \(port) ") }?.contains("suspended, remote wakeup on") == true
            }

            // On Windows' defaults, HID selective suspend off.
            let idleSince = Date.now
            try await idles(for: .seconds(600), phase: "defaults")
            _ = try await typesAndMoves("hi23", keys: ["H", "I", "D2", "D3"], to: [700, 500], phase: "defaults")
            run.note("defaults: \(try inputDevices(of: name, in: environment).map(\.power))")
            run.note(
                "defaults: Kernel-Power 566 \((try? powerLog(PowerLog.display, of: name, in: environment)) ?? "unread")"
            )
            run.note("defaults: \(try linkLines(since: idleSince).joined(separator: " | "))")

            // With selective suspend on, Windows suspends both devices and arms their remote wakeup.
            try setSelectiveSuspend(1, of: devices, in: name, environment)
            var since = Date.now
            for (round, point) in [(1, [600, 400]), (2, [700, 500])] {
                let phase = "selective suspend, round \(round)"
                if round == 1 {
                    try await idles(for: .seconds(600), phase: phase)
                } else {
                    _ = try await environment.eventually(timeout: .seconds(180)) {
                        let lines = try linkLines(since: since)
                        return isSuspended(1, in: lines) && isSuspended(2, in: lines)
                    }
                }
                let suspended = try linkLines(since: since)
                run.note("\(phase): \(try inputDevices(of: name, in: environment).map(\.power))")
                run.note("\(phase): \(suspended.joined(separator: " | "))")
                for port in [1, 2] {
                    #expect(isSuspended(port, in: suspended), "\(phase): port \(port) suspended with remote wakeup on")
                }
                since = try await typesAndMoves("ok", keys: ["O", "K"], to: point, phase: phase)
                let woken = try linkLines(since: since)
                run.note("\(phase): \(woken.joined(separator: " | "))")
                for port in [1, 2] {
                    #expect(
                        woken.contains { $0.contains("xHCI port \(port) resumed by its device") },
                        "\(phase): port \(port) woke for the input")
                }
            }
        }

        // Nothing measured names where the machine's files are, so BitLocker unlocks a moved bundle. The
        // processor, which config.json holds, stays as it was (ADR-0096).
        func unlocksAMovedBundle(_ run: WindowsRun) async throws {
            let (environment, name, spec) = (run.environment, run.name, try run.spec)
            let (machine, bundle) = (try run.configuration(), try run.bundle)
            let before = try hardware(of: name, in: environment)
            let license = try licensing(of: name, in: environment)
            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.status(of: spec)?.state == .stopped
                })
            // Check before the move, while the library still lists the machine.
            try await run.keepsOneGuest(starting: name)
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
            var after: Hardware?
            _ = try await environment.eventually(timeout: .seconds(120)) {
                after = try? hardware(of: name, in: environment)
                return after != nil
            }
            #expect(after == before, "the hardware after the move: \(String(describing: after)), before: \(before)")
            #expect(try licensing(of: name, in: environment) == license, "the license row after the move")
            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.status(of: movedSpec)?.state == .stopped
                })
        }

        // MARK: - Recovery (ADR-0060)

        static let withoutItsDisk = [
            "reg.exe", "add", "HKLM\\SYSTEM\\CurrentControlSet\\Services\\stornvme", "/v", "Start", "/t", "REG_DWORD",
            "/d", "4", "/f",
        ]
        static let failedStartsIgnored = [
            ["bcdedit.exe", "/set", "{default}", "bootstatuspolicy", "IgnoreAllFailures"],
            ["bcdedit.exe", "/set", "{default}", "recoveryenabled", "Off"],
        ]

        // A Windows that cannot reach its disk stops at INACCESSIBLE_BOOT_DEVICE at every start. With failed starts
        // ignored, as older machines do, the worker turns it off after 5 quick restarts and names
        // the stop code; with the answer file's policy Windows RE takes the failed start first.
        func stopsARestartLoop(_ run: WindowsRun) async throws {
            let name = run.name
            let entry = try run.environment.guestOutput(name, "bcdedit.exe", "/enum", "{default}")
            try await run.stops()
            try await loopsUntilTheWorkerStopsIt("\(name)-loop-a", of: run)
            if entry.contains(/bootstatuspolicy\s+DisplayBootFailures/) {
                #expect(entry.contains(/recoveryenabled\s+Yes/), "\(entry)")
                try await failsOverToRecovery("\(name)-loop-b", of: run)
            } else {
                run.note(
                    "\(name) ignores failed starts, as an older machine does, so Windows RE is not checked")
            }
        }

        // A clone of the run's machine that restarts into a start without its disk; `ignoringFailures` sets the pair
        // of older machines.
        func breaksTheStart(of clone: String, from run: WindowsRun, ignoringFailures: Bool) async throws -> UInt64 {
            let environment = run.environment
            try environment.run(environment.cli, "vm", "clone", run.name, clone)
            try await run.startsAlone(clone)
            try #require(
                try await environment.eventually(timeout: .seconds(600)) {
                    try environment.guestOutput(clone, "cmd.exe", "/c", "ver").contains("Microsoft Windows")
                }, "\(clone)'s agent did not answer")
            try IntegrationEnvironment.run(environment.cli, ["vm", "exec", clone, "--"] + Self.withoutItsDisk)
            if ignoringFailures {
                for command in Self.failedStartsIgnored {
                    try IntegrationEnvironment.run(environment.cli, ["vm", "exec", clone, "--"] + command)
                }
            }
            let mark = try environment.lastEvent(of: clone)
            _ = try? environment.exec(clone, ["shutdown.exe", "/r", "/t", "0"])
            return mark
        }

        func status(of name: String, in environment: IntegrationEnvironment) throws -> VirtualMachineStatus? {
            try environment.virtualMachines().first { $0.name == name }
        }

        // The quick restarts `vm events` counts, in order.
        func restartCounts(of name: String, after mark: UInt64, in environment: IntegrationEnvironment) throws -> [Int]
        {
            try environment.events(of: name, after: mark).compactMap { line in
                guard let match = line.firstMatch(of: /the guest restarted \((\d+) quick restarts? in a row\)/) else {
                    return line.contains("the guest restarted") ? 0 : nil
                }
                return Int(match.output.1)
            }
        }

        func removeForced(_ name: String, in environment: IntegrationEnvironment) {
            _ = try? environment.run(environment.cli, "vm", "stop", name, "--force")
            environment.remove(name)
        }

        // `vm stop --force` turns the machine off at once, its worker answering, and ends the worker.
        func forcesTheStop(of name: String, in environment: IntegrationEnvironment) async throws {
            let worker = try #require(try status(of: name, in: environment)?.workerProcessIdentifier)
            let forced = ContinuousClock.now
            let answer = try environment.run(environment.cli, "vm", "stop", name, "--force")
            #expect(answer.trimmingCharacters(in: .whitespacesAndNewlines) == "Powered \(name) off.")
            let stopped = try await environment.eventually(timeout: .seconds(10)) {
                try status(of: name, in: environment)?.state == .stopped
            }
            #expect(stopped, "\(name) was not stopped 10 s after vm stop --force")
            let detail = try status(of: name, in: environment)?.detail ?? ""
            #expect(!detail.contains("did not answer"), "\(detail)")
            #expect(
                try await environment.eventually(timeout: .seconds(10)) { kill(worker, 0) != 0 },
                "\(name)'s worker \(worker) still runs")
            print(
                "Recovery: vm stop --force stopped \(name) in "
                    + "\(IntegrationBase.duration((ContinuousClock.now - forced).seconds)).")
        }

        func loopsUntilTheWorkerStopsIt(_ clone: String, of run: WindowsRun) async throws {
            let environment = run.environment
            defer { removeForced(clone, in: environment) }
            let mark = try await breaksTheStart(of: clone, from: run, ignoringFailures: true)
            let failed = try await environment.eventually(timeout: .seconds(360)) {
                try status(of: clone, in: environment)?.state == .failed
            }
            let counts = try restartCounts(of: clone, after: mark, in: environment)
            #expect(failed, "the worker did not stop \(clone) within 6 minutes: \(counts)")
            let detail = try status(of: clone, in: environment)?.detail ?? ""
            #expect(detail.hasPrefix("Windows restarted 5 times in a row"), "\(detail)")
            #expect(counts.suffix(5) == [1, 2, 3, 4, 5], "\(counts)")
            // The read of the last frame may land after the count.
            #expect(
                try await environment.eventually(timeout: .seconds(180)) {
                    try environment.events(of: clone, after: mark).contains { line in
                        line.contains("Windows' screen showed Stop code:")
                            && (line.contains("INACCESSIBLE_BOOT_DEVICE") || line.contains("(0x7B)"))
                    }
                }, "no event named INACCESSIBLE_BOOT_DEVICE")
            #expect(detail.contains("INACCESSIBLE_BOOT_DEVICE") || detail.contains("0x7B"), "\(detail)")
        }

        func failsOverToRecovery(_ clone: String, of run: WindowsRun) async throws {
            let environment = run.environment
            defer { removeForced(clone, in: environment) }
            let mark = try await breaksTheStart(of: clone, from: run, ignoringFailures: false)
            let recovers = try await environment.eventually(timeout: .seconds(360)) {
                try ForcedStartOutcome.showsWindowsRE(environment.screenText(of: clone))
            }
            #expect(recovers, "\(clone) did not reach Windows RE: \((try? environment.screenText(of: clone)) ?? "")")
            #expect(try status(of: clone, in: environment)?.state == .running)
            #expect(try restartCounts(of: clone, after: mark, in: environment).allSatisfy { $0 < GuestRestarts.limit })
            try await forcesTheStop(of: clone, in: environment)
        }

        // A cumulative update staged with DISM is applied in Windows' shutdown, which the stop waits for: it says that
        // Windows installs updates, does not cut the machine, and Windows starts again with the update's build. A clone
        // staged with it repeats the incident.
        func stopsOverAStagedUpdate(_ run: WindowsRun) async throws {
            let (environment, name, spec) = (run.environment, run.name, try run.spec)
            let folder = URL(filePath: try #require(IntegrationEnvironment.setting("OSMATES_WINDOWS_UPDATE")))
            let pin = try String(contentsOf: folder.appending(path: "build.txt"), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let before = try WindowsServicing.build(of: name, in: environment)
            guard WindowsServicing.isOlder(before, than: pin) else {
                Issue.record(
                    "Windows is at \(before), not older than the pin's \(pin), so the step proves nothing; update fetch-test-tools.sh"
                )
                return
            }
            let forced = "\(name)-forced"
            // A clone taken while Windows runs has waited up to 2 minutes in its boot manager at its first start.
            try await run.stops()
            try environment.run(environment.cli, "vm", "clone", name, forced)
            defer { removeForced(forced, in: environment) }
            try await run.answers()
            let started = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command", "[DateTime]::UtcNow.ToFileTimeUtc()")
            let packages = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "msu" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            try WindowsServicing.stage(packages, on: name, in: environment)
            try await WindowsServicing.waitForTheStaging(on: name, in: environment)
            let mark = try environment.lastEvent(of: name)
            // What the screen showed through the stop, kept when no update screen was read.
            var frames = try StopFrames(of: name, in: environment)
            defer { frames.remove() }
            try environment.run(environment.cli, "vm", "stop", name)
            let grace = ContinuousClock.now + .seconds(35)
            while ContinuousClock.now < grace {
                frames.read()
                try await Task.sleep(for: .milliseconds(250))
            }
            let held = try environment.status(of: spec)?.state == .stopping
            if !held {
                frames.keep()
            }
            try #require(held, "the update did not hold the shutdown past the grace, so nothing was proved")
            let stopped = try await environment.eventually(timeout: .seconds(3600), every: .milliseconds(500)) {
                frames.read()
                return try environment.status(of: spec)?.state.isFinal == true
            }
            #expect(stopped, "Windows did not power off within an hour")
            let events = try environment.events(of: name, after: mark)
            let read = events.contains { $0.contains("stopping: Windows is installing updates") }
            #expect(read, "\(events)")
            if !stopped || !read {
                frames.keep()
            }
            #expect(!events.contains { $0.contains("power cut") }, "\(events)")
            #expect(try environment.status(of: spec)?.state == .stopped)
            try await run.startsAlone(name)
            try #require(
                try await environment.eventually(timeout: .seconds(1200)) {
                    try environment.guestOutput(name, "cmd.exe", "/c", "ver").contains("Microsoft Windows")
                }, "the agent did not answer within 20 minutes of the start")
            #expect(try WindowsServicing.build(of: name, in: environment) == pin)
            // The update's screens draw on the firmware framebuffer while the agent is gone: no fall back (ADR-0114).
            try noFallBack(of: name, after: mark, in: environment, "a staged update")
            #expect(
                try WindowsServicing.systemEvents(ids: [41, 6008], since: started, of: name, in: environment) == 0,
                "a power cut")
            #expect(try !WindowsServicing.rebootPending(name, in: environment))
            let next = ContinuousClock.now
            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually(timeout: .seconds(28)) {
                    try environment.status(of: spec)?.state == .stopped
                }, "the next stop took longer than 28 s")
            print(
                "Recovery: the stop after the update took "
                    + "\(IntegrationBase.duration((ContinuousClock.now - next).seconds)).")
            try await run.stops()
            let created = try environment.lastEvent(of: forced)
            try await run.startsAlone(forced, "--wait", "agent")
            // ADR-0055 point 1: a clone's first start restarts Windows once, after its agent first answers.
            try #require(
                try await environment.eventually(timeout: .seconds(300)) {
                    try environment.event("the guest restarted", of: forced, after: created) != nil
                        && environment.guestOutput(forced, "cmd.exe", "/c", "ver").contains("Microsoft Windows")
                }, "\(forced) did not restart for its new devices and answer within 5 minutes of its first start")
            try WindowsServicing.stage(packages, on: forced, in: environment)
            try await WindowsServicing.waitForTheStaging(on: forced, in: environment)
            try await startsAfterAStopForcedInTheUpdate(forced, of: run)
        }

        // The incident on purpose: the stop forced once Windows shows 15% or more of its update work. The next start
        // boots Windows, reaches Windows RE, asks for the recovery key of the drive the bitlocker step encrypted, or
        // ends as a restart loop that names its stop code; it never restarts on without a word. Windows RE's Startup
        // Repair can roll the update back and turn the machine off, and the start after that boots Windows.
        func startsAfterAStopForcedInTheUpdate(_ clone: String, of run: WindowsRun) async throws {
            let environment = run.environment
            let repairedBefore = try startupRepair(of: clone, in: environment).written
            let mark = try environment.lastEvent(of: clone)
            var frames = try StopFrames(of: clone, in: environment)
            defer { frames.remove() }
            try environment.run(environment.cli, "vm", "stop", clone)
            var percent = 0
            _ = try await environment.eventually(timeout: .seconds(1800), every: .milliseconds(500)) {
                frames.read()
                let status = try status(of: clone, in: environment)
                percent = status?.shutdownWait?.percent ?? 0
                return percent >= 15 || status?.state.isFinal == true
            }
            let events = (try? environment.events(of: clone, after: mark)) ?? []
            if percent < 15 {
                frames.keep()
            }
            try #require(percent >= 15, "Windows showed no 15% before it stopped, so nothing was repeated: \(events)")
            try await forcesTheStop(of: clone, in: environment)
            let restarted = try environment.lastEvent(of: clone)
            try await run.startsAlone(clone)
            let outcome = try await startOutcome(of: clone, in: environment)
            let counts = try restartCounts(of: clone, after: restarted, in: environment)
            #expect(outcome != nil, "\(clone) did not boot, reach Windows RE, ask for a key or turn off: \(counts)")
            var met = outcome.map(String.init(describing:)) ?? ""
            if outcome == .turnedItselfOff {
                try await run.startsAlone(clone)
                let next = try await startOutcome(of: clone, in: environment)
                #expect(
                    next == .bootedWindows,
                    "the start after \(clone) turned itself off: \(next.map(String.init(describing:)) ?? "nothing")")
                if next == .bootedWindows {
                    let repair = try startupRepair(of: clone, in: environment)
                    #expect(repair.written != repairedBefore, "Startup Repair wrote no log after the forced stop")
                    met =
                        "turned itself off after Windows RE's Startup Repair (\(repair.actions.joined(separator: "; "))), "
                        + "and the start after it booted Windows"
                }
            } else {
                #expect(outcome?.isAnswer == true, "\(met)")
            }
            print("Recovery: forced at \(percent)%, the next start of \(clone): \(met); quick restarts \(counts).")
        }

        // What a start met within 20 minutes; nil for nothing.
        func startOutcome(of name: String, in environment: IntegrationEnvironment) async throws -> ForcedStartOutcome? {
            var outcome: ForcedStartOutcome?
            _ = try await environment.eventually(timeout: .seconds(1200)) {
                if let status = try status(of: name, in: environment),
                    let ended = ForcedStartOutcome(state: status.state, detail: status.detail)
                {
                    outcome = ended
                } else if (try? environment.guestOutput(name, "cmd.exe", "/c", "ver"))?.contains("Microsoft Windows")
                    == true
                {
                    outcome = .bootedWindows
                } else {
                    outcome = ForcedStartOutcome(screen: (try? environment.screenText(of: name)) ?? "")
                }
                return outcome != nil
            }
            return outcome
        }

        static let startupRepairLog = "C:\\Windows\\System32\\LogFiles\\Srt\\SrtTrail.txt"

        // When Startup Repair last wrote its log, as a FILETIME or "0", and the repairs the log names.
        func startupRepair(of name: String, in environment: IntegrationEnvironment) throws
            -> (written: String, actions: [String])
        {
            let log = Self.startupRepairLog
            let written = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "if (Test-Path '\(log)') { (Get-Item '\(log)').LastWriteTimeUtc.ToFileTimeUtc() } else { 0 }")
            guard written != "0" else { return (written, []) }
            let text = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command", "Get-Content -Raw '\(log)'")
            return (written, ForcedStartOutcome.repairs(inStartupRepairLog: text))
        }
    }
}
