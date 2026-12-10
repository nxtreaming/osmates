import Foundation
import Testing

@testable import OSMatesDomain

// An agent sandbox's network and what it refuses (ADR-0082 point 12).
@Suite struct AgentSandboxTests {
    static func rules(_ texts: [String]) throws -> [EgressRule] {
        try texts.map { try EgressRule($0) }
    }

    static let presets = try! rules(["preset:packages", "preset:github", "preset:models"])
    static let local = try! rules([
        "tcp host:5432", "10.0.0.0/8", "192.168.64.0/24", "[fd00::/8]", "0.0.0.0/0", "[64:ff9b::/96]",
        "[::ffff:0:0/96]", "[2002::/16]", "100.64.0.0/10", "8.0.0.0/7",
    ])
    static let global = try! rules(["github.com", "*.example.com", "140.82.112.0/20", "[2606:4700::/32]:443"])

    @Test func anOpenSourceGetsThePresets() throws {
        let made = MachinePreset.agentSandbox.egress(from: EgressPolicy(mode: .open, rules: Self.local))
        #expect(made.policy == EgressPolicy(mode: .allowlist, rules: Self.presets))
        #expect(made.leftOut.isEmpty)
        #expect(
            MachinePreset.agentSandbox.egress(from: .open).policy.expandedRules.contains(try EgressRule("pypi.org")))
    }

    // 8.0.0.0/7 holds 9.0.0.0/8 and 8.8.8.8 alike, both global, so it stays.
    @Test(arguments: [EgressMode.allowlist, .blocked])
    func aLimitedSourceKeepsItsModeAndItsGlobalRules(_ mode: EgressMode) throws {
        let made = MachinePreset.agentSandbox.egress(from: EgressPolicy(mode: mode, rules: Self.local + Self.global))
        #expect(made.policy.mode == mode)
        #expect(made.policy.rules == [try EgressRule("8.0.0.0/7")] + Self.global)
        #expect(made.leftOut == Array(Self.local.dropLast()))
    }

    // Without the person's rules nothing it allows reaches the Mac or an address no Internet host has.
    @Test func neverOpenNeverWiderNeverLocal() throws {
        let sources = EgressMode.allCases.flatMap { mode in
            [[], Self.local, Self.global, Self.local + Self.global, Self.presets].map {
                EgressPolicy(mode: mode, rules: $0)
            }
        }
        for source in sources {
            let policy = MachinePreset.agentSandbox.egress(from: source).policy
            #expect(policy.mode != .open, "\(source)")
            #expect(policy.rules.allSatisfy { !MachinePreset.reachesLocally($0) }, "\(source)")
            if source.mode != .open {
                #expect(EgressEdit.replace(policy).narrows(source), "\(source)")
            }
        }
    }

    @Test func aRequestedPolicyIsThePersonsButNeverOpen() throws {
        let preset = MachinePreset.agentSandbox
        let mac = EgressPolicy(mode: .allowlist, rules: try Self.rules(["tcp host:8080"]))
        #expect(try preset.egress(from: .open, requested: mac) == mac)
        #expect(try preset.egress(from: .open, requested: .blocked) == .blocked)
        #expect(try preset.egress(from: .open, requested: nil) == preset.egress(from: .open).policy)
        #expect(throws: SandboxRefusal.openNetwork) {
            try preset.egress(from: .blocked, requested: EgressPolicy(mode: .open, rules: Self.global))
        }
    }

    @Test func refusesWhatWouldOpenIt() throws {
        let preset = MachinePreset.agentSandbox
        let policy = EgressPolicy(mode: .allowlist, rules: Self.global)
        let share = SharedFolder(name: "work", folder: URL(filePath: "/Users/me/work"))
        let refused: [(MachineSettingChange, SandboxRefusal)] = [
            (.clipboard(.both), .clipboard), (.clipboard(.toGuest), .clipboard), (.clipboard(.toMac), .clipboard),
            (.dragAndDrop(true), .dragAndDrop), (.share(share), .share), (.egress(.mode(.open)), .openNetwork),
            (.egress(.replace(EgressPolicy(mode: .open))), .openNetwork),
        ]
        for (change, refusal) in refused {
            #expect(preset.refusal(of: change, policy: policy) == refusal, "\(change)")
        }
        let allowed: [MachineSettingChange] = [
            .clipboard(.off), .dragAndDrop(false), .unshare(name: "work"), .shortcuts(.pc), .egress(.mode(.blocked)),
            .egress(.allow(try Self.rules(["tcp host:22"]))), .egress(.remove(Self.global)),
            .egress(.replace(.blocked)), .recording(.video), .mute(false), .keepsMacAwake(true),
        ]
        for change in allowed {
            #expect(preset.refusal(of: change, policy: policy) == nil, "\(change)")
        }
    }

    static func script(of command: GuestCommand) throws -> String {
        let encoded = try #require(command.arguments.last)
        let data = try #require(Data(base64Encoded: encoded))
        return try #require(String(data: data, encoding: .utf16LittleEndian))
    }

    // As LocalSystem by powershell.exe's full path, with the system's folders only.
    @Test func screenCommandsPerSystem() throws {
        let windows = try #require(SandboxScreen.machineCommands(for: .windows).first)
        #expect(SandboxScreen.machineCommands(for: .windows).count == 1)
        #expect(
            windows.arguments.prefix(4)
                == [WindowsGuestTool.powerShell.path, "-NoProfile", "-NonInteractive", "-EncodedCommand"])
        #expect(windows.environment == WindowsGuestTool.environment)
        let script = try Self.script(of: windows)
        for change in [
            "'monitor-timeout-ac', '0'", "'monitor-timeout-dc', '0'", "'standby-timeout-ac', '0'",
            "'standby-timeout-dc', '0'", "'/setacvalueindex', 'SCHEME_CURRENT', 'SUB_VIDEO', 'VIDEOCONLOCK', '0'",
            "'/setdcvalueindex', 'SCHEME_CURRENT', 'SUB_VIDEO', 'VIDEOCONLOCK', '0'",
            "'/setacvalueindex', 'SCHEME_CURRENT', 'SUB_NONE', 'CONSOLELOCK', '0'",
            "'/setdcvalueindex', 'SCHEME_CURRENT', 'SUB_NONE', 'CONSOLELOCK', '0'", "'/setactive', 'SCHEME_CURRENT'",
        ] {
            #expect(script.contains(change), "\(change)")
        }
        #expect(script.contains(#"Join-Path $env:SystemRoot 'System32\powercfg.exe'"#))
        #expect(script.contains(#"Microsoft\Windows\CurrentVersion\Policies\System"#))
        #expect(script.contains("-Name InactivityTimeoutSecs -Value 0 -Type DWord"))
        #expect(script.contains("exit \(SandboxScreen.restartCode)"))
        #expect(script.contains(#"Policies\Microsoft\Power\PowerSettings"#))
        #expect(
            SandboxScreen.machineCommands(for: .macOS).map(\.arguments)
                == [["/usr/bin/pmset", "-a", "displaysleep", "0", "sleep", "0"]])
        #expect(SandboxScreen.machineCommands(for: .linux).isEmpty)
        for command in SandboxScreen.machineCommands(for: .windows) + SandboxScreen.machineCommands(for: .macOS) {
            #expect(command.user == nil && !command.runsOnDesktop && command.timeout == .seconds(60))
        }
    }

    // In the account's own session, which the agent checks is the one at the screen; the name never goes in a script.
    @Test func theWindowsAccountCommandRunsOnItsDesktop() throws {
        let commands = try SandboxScreen.accountCommands(for: .windows, user: "Jane Doe")
        let command = try #require(commands.first)
        #expect(commands.count == 1)
        #expect(command.runsOnDesktop && command.user == "Jane Doe" && command.timeout == .seconds(60))
        #expect(command.arguments.first == WindowsGuestTool.powerShell.path)
        let script = try Self.script(of: command)
        #expect(!script.contains("Jane"))
        // SPI_SETSCREENSAVEACTIVE and SPI_SETSCREENSAVESECURE, then their GET pair.
        #expect(script.contains("@(0x11, 0x77)") && script.contains("0x10") && script.contains("0x76"))
        #expect(script.contains(#"HKCU:\Software\Policies\Microsoft\Windows\Control Panel\Desktop"#))
    }

    // Windows PowerShell under -EncodedCommand otherwise exits 1 when the last command left $? false, as the account
    // script's read of a policy key that is absent does.
    @Test func bothWindowsScriptsEndWithAnExplicitExit() throws {
        let machine = try #require(SandboxScreen.machineCommands(for: .windows).first)
        let account = try #require(try SandboxScreen.accountCommands(for: .windows, user: "ana").first)
        for command in [machine, account] {
            let lines = try Self.script(of: command).split(whereSeparator: \.isNewline)
            #expect(lines.last?.trimmingCharacters(in: .whitespaces) == "exit 0")
            #expect(lines.dropLast().last?.trimmingCharacters(in: .whitespaces) == "}", "after the try and catch")
        }
    }

    // The account's name is the last argument, outside the script.
    @Test func theMacOSAccountCommandTakesTheNameAsAnArgument() throws {
        let commands = try SandboxScreen.accountCommands(for: .macOS, user: "ana")
        #expect(commands.count == 1)
        let arguments = try #require(commands.first?.arguments)
        #expect(arguments.prefix(2) == ["/bin/sh", "-c"] && arguments.suffix(2) == ["sh", "ana"])
        #expect(!arguments[2].contains("ana"))
        #expect(arguments[2].contains("defaults -currentHost write com.apple.screensaver idleTime -int 0"))
        #expect(try SandboxScreen.accountCommands(for: .linux, user: "ana").isEmpty)
        for name in ["Jane Doe", "ana'; reboot", "-x", ""] {
            #expect(throws: (any Error).self, "\(name)") { try SandboxScreen.accountCommands(for: .macOS, user: name) }
        }
    }

    @Test func aFailureSaysHowTheCommandEnded() throws {
        let windows = try #require(SandboxScreen.machineCommands(for: .windows).first)
        let limit = "the machine inactivity limit locks Windows after 900 s until it next starts"
        #expect(
            SandboxScreen.failure(
                of: windows, GuestCommandResult(exitCode: 3010, standardError: Data(" \(limit)\n".utf8)))
                == "powershell.exe exited with 3010: \(limit)")
        #expect(
            SandboxScreen.failure(of: windows, GuestCommandResult(exitCode: nil, timedOut: true))
                == "powershell.exe did not end within 60 s")
        let mac = GuestCommand(["/usr/bin/pmset", "-a", "displaysleep", "0"])
        #expect(
            SandboxScreen.failure(of: mac, GuestCommandResult(exitCode: nil, signal: 9)) == "pmset ended by signal 9")
    }

    // Windows PowerShell under -EncodedCommand writes its progress records around the reason as CLIXML; the scripts
    // make none, and what is left of them stays out of the event.
    @Test func aWindowsFailureLeavesPowerShellsRecordsOut() throws {
        let windows = try #require(SandboxScreen.machineCommands(for: .windows).first)
        let limit = "the machine inactivity limit locks Windows after 300 s until it next starts"
        let written = "#< CLIXML\r\n\(limit)" + PowerShellStandardErrorTests.progress
        #expect(
            SandboxScreen.failure(of: windows, GuestCommandResult(exitCode: 3010, standardError: Data(written.utf8)))
                == "powershell.exe exited with 3010: \(limit)")
        let account = try #require(try SandboxScreen.accountCommands(for: .windows, user: "ana").first)
        for command in [windows, account] {
            #expect(try Self.script(of: command).hasPrefix("$ProgressPreference = 'SilentlyContinue'\n"))
        }
    }
}
